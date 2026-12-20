// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import os

private let onboardingRootLog = Logger(subsystem: "app.solstone.swift", category: "onboarding")

struct OnboardingRootView: View {
    @Environment(OnboardingFlow.self) private var onboardingFlow

    var body: some View {
        NavigationStack {
            switch self.onboardingFlow.step {
            case .welcome:
                WelcomeScreen()
            case .done:
                Color.clear
            }
        }
        .interactiveDismissDisabled()
        .onAppear {
            onboardingRootLog.info("OnboardingRootView presenting \(self.onboardingFlow.step.rawValue, privacy: .public) screen")
        }
        .onChange(of: self.onboardingFlow.step) { _, newStep in
            onboardingRootLog.info("OnboardingRootView presenting \(newStep.rawValue, privacy: .public) screen")
        }
    }
}

struct OnboardingScaffold<Content: View>: View {
    let title: String
    let subtitle: String
    let titleAccessibilityIdentifier: String?
    let showsBrandMark: Bool
    let ground: Color
    let alignment: HorizontalAlignment
    let content: Content

    init(
        title: String,
        subtitle: String,
        titleAccessibilityIdentifier: String? = nil,
        showsBrandMark: Bool = false,
        ground: Color = .deckGround,
        alignment: HorizontalAlignment = .leading,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.titleAccessibilityIdentifier = titleAccessibilityIdentifier
        self.showsBrandMark = showsBrandMark
        self.ground = ground
        self.alignment = alignment
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: self.alignment, spacing: 24) {
                if self.showsBrandMark {
                    WelcomeIllustration()
                }

                VStack(alignment: self.alignment, spacing: 12) {
                    self.titleView
                    self.subtitleView
                }

                self.content
            }
            .frame(maxWidth: self.isCentered ? 600 : .infinity, alignment: self.frameAlignment)
            .frame(maxWidth: .infinity, alignment: self.frameAlignment)
            .padding(24)
        }
        .defaultScrollAnchor(self.showsBrandMark ? .center : .top, for: .alignment)
        .background(self.ground.ignoresSafeArea())
    }

    private var isCentered: Bool {
        self.alignment == .center
    }

    private var frameAlignment: Alignment {
        self.isCentered ? .center : .leading
    }

    @ViewBuilder
    private var titleView: some View {
        if let titleAccessibilityIdentifier {
            self.titleText
                .accessibilityIdentifier(titleAccessibilityIdentifier)
        } else {
            self.titleText
        }
    }

    /// Onboarding is the first surface an owner sees, so it carries the brand face
    /// rather than the system's — the same pairing the shell uses everywhere else:
    /// Comfortaa names the thing, SF carries what has to be read closely.
    @ViewBuilder
    private var titleText: some View {
        if self.isCentered {
            Text(self.title)
                .font(ShellFont.display(30, relativeTo: .largeTitle))
                .multilineTextAlignment(.center)
        } else {
            Text(self.title)
                .font(ShellFont.display(30, relativeTo: .largeTitle))
        }
    }

    @ViewBuilder
    private var subtitleView: some View {
        if self.isCentered {
            Text(self.subtitle)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        } else {
            Text(self.subtitle)
                .font(.body)
                .foregroundStyle(.secondary)
        }
    }
}

private struct WelcomeIllustration: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
                .rotationEffect(.degrees(-9))
            self.trail
            Image("SolWordmark")
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
                .scaleEffect(self.appeared || self.reduceMotion ? 1 : 0.85)
            self.trail
            Image(systemName: "book.closed")
                .rotationEffect(.degrees(9))
        }
        .font(.system(size: 42, weight: .light))
        .foregroundStyle(Color.inkSoft)
        .accessibilityHidden(true)
        .onAppear {
            withAnimation(self.reduceMotion ? nil : .easeOut(duration: 0.55)) {
                self.appeared = true
            }
        }
    }

    private var trail: some View {
        HStack(spacing: 5) {
            ForEach(0..<3) { _ in
                Circle().frame(width: 3, height: 3)
            }
        }
    }
}
