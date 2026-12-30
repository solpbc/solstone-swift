// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SwiftUI
import WatchKit

/// The active face (2026-10-29). The first screen is the sun arc, an error pill when something
/// needs attention, and the one control. Everything else, the time running included, is in one
/// panel below the fold, reached with the Crown or by tapping the error pill. Text only
/// ever sits on an underlay: a standard material behind the pill and the panel, and system glass
/// on the control.
struct WatchHomeView: View {
    let model: WatchSessionModel
    let captureModel: WatchCaptureModel
    var watchGlowSupported: Bool = false
    var onOpenGlow: (() -> Void)? = nil
    var onShowGlowGuide: (() -> Void)? = nil
    var onScrollPhaseChanged: ((WatchHomeScrollPhase, CGFloat) -> Void)? = nil
    var onScrollOffsetChanged: ((CGFloat) -> Void)? = nil
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let panelID = "watchHome.panel"

    var body: some View {
        let face = watchFaceModel(
            for: self.captureModel.presentation,
            isReachable: self.model.isReachable
        )
        let hero = watchHomeHero(
            model: face,
            status: self.captureModel.presentation.status,
            sessionStartedAt: self.captureModel.presentation.sessionStartedAt,
            now: Date()
        )

        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 0) {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            if face.stateColorRole == .alert {
                                self.attentionPill(face.stateWord) {
                                    withAnimation {
                                        reader.scrollTo(Self.panelID, anchor: .top)
                                    }
                                }
                                .padding(.bottom, 8)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .containerRelativeFrame(.vertical)

                        self.panel(hero: hero, face: face)
                            .id(Self.panelID)
                            .padding(.bottom, 8)
                    }
                    .padding(.horizontal, 8)
                }
                .onScrollPhaseChange { _, newPhase, context in
                    let relativeOffset = context.geometry.contentOffset.y + context.geometry.contentInsets.top
                    let mapped: WatchHomeScrollPhase = switch newPhase {
                    case .idle: .idle
                    case .tracking, .interacting: .interacting
                    case .decelerating: .decelerating
                    case .animating: .animating
                    }
                    self.onScrollPhaseChanged?(mapped, relativeOffset)
                }
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top
                } action: { _, relativeOffset in
                    self.onScrollOffsetChanged?(relativeOffset)
                }
#if DEBUG && targetEnvironment(simulator)
                .task {
                    let args = ProcessInfo.processInfo.arguments
                    if args.contains("--watch-glow-scroll-guide") {
                        try? await Task.sleep(for: .milliseconds(400))
                        reader.scrollTo("watchHome.glowGuideButton", anchor: .bottom)
                        return
                    }
                    guard WatchFaceDebugScene.isScrolled(from: args) else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    reader.scrollTo(Self.panelID, anchor: .top)
                }
#endif
            }

            // The scroll ends above the control, so only the sun arc is ever behind its glass.
            self.controlButton
                .padding(.horizontal, 8)
                .padding(.top, 4)
                .padding(.bottom, 2)
        }
        .accessibilityActions {
            if self.watchGlowSupported, let onOpenGlow = self.onOpenGlow {
                Button(AppStrings.ios_glow_home_action_a11y(), action: onOpenGlow)
            }
        }
    }
}

private extension WatchHomeView {
    /// A glow is still on the watch: the phone hasn't confirmed it yet.
    var glowPending: Bool { (self.model.glowOutbox?.pendingCount ?? 0) > 0 }

    /// A standard material behind text over the sun arc, or an opaque fill under Reduce Transparency.
    @ViewBuilder
    func underlay(_ shape: some Shape) -> some View {
        if self.reduceTransparency {
            shape.fill(Color(watchHex: WatchHomePalette.underlayOpaque))
        } else {
            shape.fill(.regularMaterial)
        }
    }

    /// The error, small, on the first screen. A tap scrolls the details panel into view.
    func attentionPill(_ message: String, showDetails: @escaping () -> Void) -> some View {
        Button(action: showDetails) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(watchHex: WatchHomePalette.alertDot))
                    .frame(width: 7, height: 7)
                Text(message)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color(watchHex: WatchHomePalette.alert))
                    .multilineTextAlignment(.center)
                    .lineLimit(5)
                    .minimumScaleFactor(0.8)
            }
            // Tight, so a five-line notice fits above the button on the smallest watch.
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minHeight: 44)
            // A capsule at the usual height. A fixed radius keeps a taller notice's corners clear of its text.
            .background { self.underlay(RoundedRectangle(cornerRadius: 22, style: .continuous)) }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(message)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("watchHome.attentionPill")
    }

    func panel(hero: WatchHomeHero, face: WatchFaceModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            self.panelHeader(hero: hero, face: face)
            let presentation = self.captureModel.presentation
            if presentation.status == .needsAttention(.permissionDenied), presentation.settingsRoute == .microphone {
                self.smallLine(AppStrings.ios_watchhomeview_microphonehelp())
                    .padding(.top, 4)
            }

            self.rule

            VStack(alignment: .leading, spacing: 5) {
                ForEach(face.detailRows, id: \.label) { row in
                    HStack(spacing: 8) {
                        Text(row.label)
                            .minimumScaleFactor(0.7)
                        Spacer(minLength: 6)
                        Text("\(row.value)")
                            .monospacedDigit()
                            .minimumScaleFactor(0.7)
                    }
                    .font(.caption)
                    .foregroundStyle(Color(watchHex: WatchHomePalette.calm))
                }

                if let subtext = face.compactHandoff?.subtext {
                    self.smallLine(subtext)
                }

                if self.glowPending {
                    self.smallLine(AppStrings.ios_glow_watch_pending())
                }

                Text(face.linkLine)
                    .font(.caption)
                    .foregroundStyle(Color(watchHex: WatchHomePalette.calm))
                    .minimumScaleFactor(0.7)
            }

            self.rule

            VStack(alignment: .leading, spacing: 4) {
                if let trustLine = face.trustLine {
                    self.smallLine(trustLine)
                }
                self.smallLine(AboutBlock.line(
                    name: AppStrings.ios_services_watchapp(),
                    version: AppVersion.shortVersion,
                    build: AppVersion.build,
                    os: AppStrings.ios_services_watchline(),
                    osVersion: WKInterfaceDevice.current().systemVersion
                ))
                self.smallLine(AboutBlock.line(
                    name: AppStrings.ios_services_journalline(), isJournal: true,
                    version: self.model.journalVersion.version ?? "",
                    build: self.model.journalVersion.journalBuild ?? "",
                    os: self.model.journalVersion.journalOS ?? "",
                    osVersion: self.model.journalVersion.journalOSVersion ?? "",
                    arch: self.model.journalVersion.journalArch ?? "",
                    isCurrent: self.model.journalVersion.isCurrent,
                    observedAt: self.model.journalVersion.versionObservedAt,
                    now: Date()
                ))

                if self.watchGlowSupported, let onShowGlowGuide = self.onShowGlowGuide {
                    self.rule
                    Button {
                        WKInterfaceDevice.current().play(.click)
                        onShowGlowGuide()
                    } label: {
                        Text(AppStrings.ios_glow_settings_guide_button())
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color(watchHex: WatchHomePalette.calm))
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .id("watchHome.glowGuideButton")
                    .accessibilityIdentifier("watchHome.glowGuideButton")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { self.underlay(RoundedRectangle(cornerRadius: 18, style: .continuous)) }
    }

    /// The panel's lead: the time running while it's on, otherwise the state in a word, or the error.
    @ViewBuilder
    func panelHeader(hero: WatchHomeHero, face: WatchFaceModel) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if hero.elapsedDisplay != nil, let start = self.captureModel.presentation.sessionStartedAt {
                TimelineView(WatchHomeElapsedSchedule(
                    sessionStart: start,
                    sceneActive: self.scenePhase == .active,
                    luminanceReduced: self.isLuminanceReduced
                )) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(start)))
                    Text(watchElapsedDisplay(seconds: elapsed))
                        .font(.largeTitle.monospacedDigit())
                        .foregroundStyle(Color(watchHex: hero.elapsedHex))
                        .minimumScaleFactor(0.45)
                        .lineLimit(1)
                }
                Text(SourceVocabulary.watchPanelRunning)
                    .font(.footnote)
                    .foregroundStyle(Color(watchHex: WatchHomePalette.calm))
            } else {
                Text(hero.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color(watchHex: hero.titleHex))
                    .minimumScaleFactor(0.6)
                    .lineLimit(hero.titleLineLimit)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(self.headerAccessibilityLabel(hero: hero, face: face))
    }

    func headerAccessibilityLabel(hero: WatchHomeHero, face: WatchFaceModel) -> String {
        if hero.elapsedDisplay != nil, let start = self.captureModel.presentation.sessionStartedAt {
            let elapsed = max(0, Int(Date().timeIntervalSince(start)))
            return AppStrings.ios_presentation_watchhomeview_n8("\(SourceVocabulary.watchPanelRunning)", "\(watchElapsedSpoken(seconds: elapsed))")
        }
        return hero.title
    }

    var rule: some View {
        Rectangle()
            .fill(Color(watchHex: WatchHomePalette.calm).opacity(0.28))
            .frame(height: 1)
            .padding(.top, 9)
            .padding(.bottom, 7)
    }

    func smallLine(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(Color(watchHex: WatchHomePalette.calm))
            .minimumScaleFactor(0.7)
            .fixedSize(horizontal: false, vertical: true)
    }

    var controlHint: String {
        switch self.captureModel.controlState {
        case .start:
            AppStrings.ios_watchhomeview_turnsthesolstoneappon()
        case .starting:
            AppStrings.ios_watch_controlhint_starting()
        case .stop:
            AppStrings.ios_watch_controlhint_native()
        }
    }

    /// The one control, in the bottom bar: prominent glass tinted orange to start, plain glass to stop.
    @ViewBuilder
    var controlButton: some View {
        let state = self.captureModel.controlState
        let style = watchHomeControlStyle(state)
        let button = Button {
            if state.tapStops {
                self.captureModel.stop()
            } else {
                self.captureModel.start()
            }
        } label: {
            Text(style.label)
                .font(.headline.weight(.semibold))
                .foregroundStyle(Color(watchHex: style.labelHex))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: WatchHomeControlStyle.minHeight)
        }
        .buttonBorderShape(.capsule)
        .accessibilityLabel(style.label)
        .accessibilityHint(self.controlHint)

        if let tintHex = style.tintHex {
            button
                .buttonStyle(.glassProminent)
                .tint(Color(watchHex: tintHex))
        } else {
            button
                .buttonStyle(.glass)
        }
    }
}

private extension Color {
    init(watchHex hex: String) {
        let rgb = SunArcOKLab.rgb(fromHex: hex)
        self.init(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1)
    }
}
