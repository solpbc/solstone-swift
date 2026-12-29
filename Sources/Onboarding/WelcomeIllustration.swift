// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// The vector layers share a 325 × 187 artboard. Only the dots move between
/// the device and book. The last frame is also the reduced-motion still.
struct WelcomeIllustration: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: Date?
    @State private var replay = 0

    var body: some View {
        VStack(spacing: 0) {
            TimelineView(.animation(minimumInterval: 1 / 60, paused: self.start == nil || self.reduceMotion)) { tick in
                let time = self.start.map { tick.date.timeIntervalSince($0) } ?? 5
                self.scene(self.reduceMotion ? 5 : time)
            }
            .aspectRatio(325 / 187, contentMode: .fit)
            .accessibilityHidden(true)
            .overlay(alignment: .topTrailing) {
                if !self.reduceMotion {
                    Button {
                        self.replay += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 19, weight: .semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.inkSoft)
                    .accessibilityLabel(AppStrings.ios_onboarding_replay())
                    .accessibilityIdentifier("welcome.replay")
                }
            }
            HStack(alignment: .top, spacing: 8) {
                Text(AppStrings.ios_onboarding_ondevice()).frame(maxWidth: .infinity)
                Text(AppStrings.ios_app_inyourjournal()).frame(maxWidth: .infinity)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.inkSoft)
            .multilineTextAlignment(.center)
            // Each caption has half the picture's width, too narrow for a long word at the largest sizes.
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        }
        .frame(maxWidth: 410)
        .task(id: self.replay) {
            guard !self.reduceMotion else { return }
            self.start = Date()
            try? await Task.sleep(for: .milliseconds(4_200))
            if !Task.isCancelled { self.start = nil }
        }
    }

    private func layer(_ name: String) -> some View {
        Image("Welcome" + name).resizable().scaledToFit()
    }

    private func scene(_ time: Double) -> some View {
        GeometryReader { bounds in
            let unit = bounds.size.width / 325
            let rise = Self.fraction(time, 1.64, 2.74)
            let ink = Self.fraction(time, 2.37, 2.85)
            ZStack {
                self.layer(UIDevice.current.userInterfaceIdiom == .pad ? "Tablet" : "Phone")
                self.layer("Sun").opacity(rise).offset(y: (1 - rise) * unit * 24)
                self.layer("Book").opacity(0.34 + 0.66 * Self.fraction(time, 1.64, 3.1))
                self.layer("Ink").opacity(ink).offset(y: (1 - ink) * unit * 4)
                ForEach(0..<3) { index in
                    let local = time - 0.26 * Double(index)
                    let wait = Self.fraction(local, 0.33, 0.84)
                    let flight = Self.fraction(local, 1.57, 2.77)
                    self.layer(["First", "Second", "Third"][index])
                        .opacity(wait)
                        .offset(y: (wait - 1) * 8 * unit)
                    Circle()
                        .fill(index == 2 ? Color.solSavedGreen : Color.solOrange)
                        .frame(width: unit * 10, height: unit * 10)
                        .position(x: unit * (78 + flight * 132), y: unit * (111 - 34 * sin(.pi * flight)))
                        .opacity(Self.fraction(local, 1.57, 1.72) - Self.fraction(local, 2.77, 2.92))
                }
            }
        }
    }

    private static func fraction(_ time: Double, _ from: Double, _ to: Double) -> Double {
        let t = max(0, min(1, (time - from) / (to - from)))
        return t * t * (3 - 2 * t)
    }
}
