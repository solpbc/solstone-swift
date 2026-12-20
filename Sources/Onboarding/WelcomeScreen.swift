// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import os

private let onboardingWelcomeLog = Logger(subsystem: "app.solstone.swift", category: "onboarding")

struct WelcomeScreen: View {
    @Environment(OnboardingFlow.self) private var onboardingFlow
    @Environment(AppConfig.self) private var appConfig
    @Environment(\.colorScheme) private var scheme
    @State private var isShowingPairFlow = false
    @State private var didAutoAdvance = false

    private var pairStart: PairFlowView.PairFlowStart {
        #if SOLSTONE_SPL2
        if self.appConfig.pendingKeyedMark { return .resumeKeyed }
        #endif
        return .ceremony
    }

    var body: some View {
        WelcomeLayoutView(
            title: AppStrings.ios_onboarding_body7(),
            subtitle: AppStrings.ios_onboarding_localintro()
        ) { compactHeight in
            VStack(spacing: compactHeight ? 8 : 12) {
                Button(AppStrings.ios_onboarding_startlocal()) {
                    WelcomeSetup.notNow(onboarding: self.onboardingFlow)
                }
                .buttonStyle(WelcomeButtonStyle(primary: true, compactHeight: compactHeight))
                .accessibilityIdentifier("welcome.notNow")
                .accessibilityHint(AppStrings.ios_onboarding_starthint())

                CreateJournalButton()
                    .buttonStyle(WelcomeButtonStyle(primary: false, compactHeight: compactHeight))

                #if SOLSTONE_SPL2
                if self.appConfig.pendingKeyedMark {
                    Text(AppStrings.ios_pairing_approval_pending())
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                }
                #endif
                Button {
                    self.isShowingPairFlow = true
                } label: {
                    if self.pairStart == .ceremony {
                        Text(AppStrings.ios_onboarding_havejournal())
                            .frame(maxWidth: .infinity, minHeight: 44)
                    } else {
                        Text(AppStrings.ios_home_taprecoveryretry())
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .buttonStyle(.plain)
                .font(.body.weight(.semibold))
                .foregroundStyle(self.scheme == .dark ? Color.solOrange : Color.textOrangeAA)
                .controlSize(.large)
                .accessibilityIdentifier("welcome.alreadyHaveOne")
            }
        }
        .navigationDestination(isPresented: self.$isShowingPairFlow) {
            PairFlowView(
                startMode: self.pairStart,
                onBack: {
                    self.isShowingPairFlow = false
                },
                onComplete: {
                    WelcomeSetup.finishIfMarkConfirmed(
                        onboarding: self.onboardingFlow,
                        appConfig: self.appConfig
                    )
                }
            )
        }
        .navigationTitle("")
        .onAppear {
            guard !self.didAutoAdvance else { return }
            guard ProcessInfo.processInfo.arguments.contains("--integration-test-onboarding") else { return }
            self.didAutoAdvance = true
            onboardingWelcomeLog.info("onboarding auto-advancing welcome")
            WelcomeSetup.notNow(onboarding: self.onboardingFlow)
        }
    }
}

nonisolated enum WelcomeLayout {
    static func isWide(size: CGSize, isAccessibilitySize: Bool) -> Bool {
        size.width > size.height && size.width >= 540 && !isAccessibilitySize
    }

    static func isCompactHeight(size: CGSize) -> Bool {
        size.height < 450
    }
}

private struct WelcomeLayoutView<Actions: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let subtitle: String
    @ViewBuilder var actions: (_ compactHeight: Bool) -> Actions

    var body: some View {
        GeometryReader { window in
            let wide = WelcomeLayout.isWide(
                size: window.size,
                isAccessibilitySize: self.typeSize.isAccessibilitySize
            )
            let compactHeight = wide && WelcomeLayout.isCompactHeight(size: window.size)
            ScrollView {
                VStack(alignment: wide ? .leading : .center, spacing: 0) {
                    Image("WelcomeLockup")
                        .resizable()
                        .scaledToFit()
                        .frame(width: compactHeight ? 115 : 145)
                        .accessibilityHidden(true)
                        .padding(.bottom, compactHeight ? 8 : 22)

                    let layout = wide
                        ? AnyLayout(HStackLayout(spacing: compactHeight ? 24 : 44))
                        : AnyLayout(VStackLayout(spacing: 28))
                    layout {
                        WelcomeIllustration()
                        VStack(alignment: wide ? .leading : .center, spacing: compactHeight ? 6 : 14) {
                            Text(self.title)
                                .font(ShellFont.display(compactHeight ? 24 : (wide ? 34 : 29), relativeTo: .largeTitle))
                                .tracking(-0.8)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityAddTraits(.isHeader)
                            Text(self.subtitle)
                                .font(.body)
                                .lineSpacing(compactHeight ? 1 : 3)
                                .foregroundStyle(Color.inkSoft)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: wide ? 414 : 345, alignment: wide ? .leading : .center)
                            self.actions(compactHeight)
                                .frame(maxWidth: 372)
                                .padding(.top, compactHeight ? 6 : 14)
                        }
                        .multilineTextAlignment(wide ? .leading : .center)
                        .frame(maxWidth: 420)
                    }
                    .frame(maxWidth: wide ? 980 : 420, maxHeight: .infinity)
                }
                .frame(maxWidth: wide ? 980 : 420, alignment: wide ? .leading : .center)
                .padding(.horizontal, 24)
                .padding(.top, compactHeight ? 10 : 18)
                .padding(.bottom, compactHeight ? 12 : 26)
                .frame(maxWidth: .infinity, minHeight: window.size.height)
            }
        }
        .background(Color.deckGround.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct WelcomeButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    let primary: Bool
    var compactHeight: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15)
        let raised = self.scheme == .dark ? Color.deckSurfaceRaised : Color.solCreamBright
        return configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(self.primary ? Color.inkOnBrand : Color.primary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, self.compactHeight ? 8 : 10)
            .frame(maxWidth: .infinity, minHeight: self.compactHeight ? 44 : 50)
            .background(self.primary ? Color.solOrange : raised, in: shape)
            .overlay(shape.stroke(self.primary ? .clear : Color.deckHairline))
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
