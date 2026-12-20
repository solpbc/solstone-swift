// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import os

private let onboardingWelcomeLog = Logger(subsystem: "app.solstone.swift", category: "onboarding")

struct WelcomeScreen: View {
    @Environment(OnboardingFlow.self) private var onboardingFlow
    @Environment(AppConfig.self) private var appConfig
    @State private var isShowingPairFlow = false
    @State private var didAutoAdvance = false

    private var pairStart: PairFlowView.PairFlowStart {
        #if SOLSTONE_SPL2
        if self.appConfig.pendingKeyedMark { return .resumeKeyed }
        #endif
        return .ceremony
    }

    var body: some View {
        OnboardingScaffold(
            title: AppStrings.ios_onboarding_body7(),
            subtitle: AppStrings.ios_onboarding_localintro(),
            showsBrandMark: true,
            ground: .deckGround,
            alignment: .center
        ) {
            VStack(alignment: .center, spacing: 16) {
                Button(AppStrings.ios_onboarding_startlocal()) {
                    WelcomeSetup.notNow(onboarding: self.onboardingFlow)
                }
                .buttonStyle(JournalSetupPrimaryButtonStyle())
                .accessibilityIdentifier("welcome.notNow")
                .accessibilityHint(AppStrings.ios_onboarding_starthint())

                CreateJournalButton()
                    .buttonStyle(JournalSetupSecondaryButtonStyle())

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
                .foregroundStyle(.secondary)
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
