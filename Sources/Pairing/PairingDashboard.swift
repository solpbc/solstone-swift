// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// A small, noninteractive dashboard, accompanied by the full written route.
/// Never request a real invitation from the example.
struct PairingDashboard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var stage = 3

    private var isDark: Bool { self.colorScheme == .dark }
    private var sidebarFill: Color { self.isDark ? Color.deckSurfaceRaised : Color.solCreamBright }
    private var canvasFill: Color { self.isDark ? Color.deckSurface : Color.solCream }
    private var cardFill: Color { self.isDark ? Color.deckGround : .white }
    private var barFill: Color { self.isDark ? Color.inkSoft.opacity(0.28) : Color.brown.opacity(0.22) }
    private var cardTitleBarFill: Color { self.isDark ? Color.inkSoft.opacity(0.36) : Color.brown.opacity(0.3) }
    private var cardSubBarFill: Color { self.isDark ? Color.inkSoft.opacity(0.2) : Color.brown.opacity(0.16) }
    private var borderStroke: Color { self.isDark ? Color.deckHairline : Color.brown.opacity(0.24) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0..<4) { index in
                    Capsule().fill(self.barFill).frame(width: index % 2 == 0 ? 58 : 48, height: 6)
                }
                Text(AppStrings.ios_onboarding_demonetwork())
                    .padding(7)
                    .background(Color.solOrange.opacity(self.isDark ? 0.34 : 0.28), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(alignment: .bottomTrailing) { self.tap(self.stage == 0) }
            }
            .padding(10)
            .frame(maxHeight: .infinity)
            .background(self.sidebarFill)

            VStack(alignment: .leading, spacing: 10) {
                self.placeholder
                self.placeholder
                self.placeholder
                Text(AppStrings.ios_onboarding_demodevices())
                Text(AppStrings.ios_onboarding_demopair())
                    .foregroundStyle(Color.inkOnBrand)
                    .padding(8)
                    .background(Color.solOrange, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(alignment: .bottomTrailing) { self.tap(self.stage == 2) }
            }
            .padding(12)
            .fixedSize(horizontal: false, vertical: true)
            .offset(y: self.stage == 0 ? 0 : -52)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipped()
        }
        .frame(maxWidth: 352, minHeight: 156, maxHeight: 156)
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .background(self.canvasFill)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(self.borderStroke))
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task(id: self.reduceMotion) {
            guard !self.reduceMotion else { self.stage = 3; return }
            self.stage = 0
            do {
                try await Task.sleep(for: .milliseconds(1_250))
                withAnimation(.easeInOut(duration: 0.75)) { self.stage = 1 }
                try await Task.sleep(for: .milliseconds(1_100))
                withAnimation { self.stage = 2 }
                try await Task.sleep(for: .milliseconds(1_150))
                withAnimation { self.stage = 3 }
            } catch { return }
        }
    }

    private var placeholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Capsule().fill(self.cardTitleBarFill).frame(width: 64, height: 6)
            Capsule().fill(self.cardSubBarFill).frame(height: 5)
        }
        .padding(10)
        .frame(height: 42)
        .background(self.cardFill, in: RoundedRectangle(cornerRadius: 8))
    }

    private func tap(_ visible: Bool) -> some View {
        Circle().fill(self.isDark ? Color.inkSoft : Color.brown).frame(width: 18, height: 18)
            .overlay(Circle().stroke(self.isDark ? Color.deckGround : .white, lineWidth: 2))
            .offset(x: 5, y: 5)
            .opacity(visible && !self.reduceMotion ? 1 : 0)
    }
}
