// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import SwiftUI

private enum GlowColors {
    static let ink = Color(white: 26 / 255)
    static let paper = Color(red: 254 / 255, green: 252 / 255, blue: 248 / 255)
    static let action = Color(red: 232 / 255, green: 145 / 255, blue: 58 / 255)
    static let notice = Color(red: 30 / 255, green: 25 / 255, blue: 22 / 255)
    static let cream = Color(red: 252 / 255, green: 243 / 255, blue: 228 / 255)
    static let link = Color(red: 242 / 255, green: 164 / 255, blue: 81 / 255)
}

struct GlowGuide: View {
    let accept: () -> Void

    var body: some View {
        let dual = AVCaptureMultiCamSession.isMultiCamSupported
        ViewThatFits(in: .vertical) {
            self.card(dual)
            ScrollView { self.card(dual) }
        }
        .frame(maxWidth: 420)
        .padding(24)
    }

    private func card(_ dual: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(AppStrings.ios_glow_guide_mobile_title()).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(self.introduction(dual))
            Text(AppStrings.ios_glow_guide_mobile_gestures_one())
            if self.controls.bubbleMuted {
                Text(AppStrings.ios_glow_guide_mobile_gestures_two_camerasoff())
            } else {
                Text(dual ? AppStrings.ios_glow_guide_mobile_gestures_two_dual() : AppStrings.ios_glow_guide_mobile_gestures_two_single())
            }
            Text(AppStrings.ios_glow_guide_mobile_gestures_three_ios())
            Button(action: self.accept) {
                Text(AppStrings.ios_glow_guide_mobile_cta())
                    .font(.headline)
                    .foregroundStyle(GlowColors.ink)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(GlowColors.action, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .foregroundStyle(GlowColors.ink)
        .background(GlowColors.paper, in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.primary.opacity(0.15)))
    }

    private let controls = GlowPreferences.load()
    private func introduction(_ dual: Bool) -> String {
        if self.controls.bubbleMuted { return AppStrings.ios_glow_guide_mobile_body_camerasoff() }
        if dual && self.controls.cameras.split { return AppStrings.ios_glow_guide_mobile_body_both() }
        return self.controls.cameras.primaryFront ? AppStrings.ios_glow_guide_mobile_body_front() : AppStrings.ios_glow_guide_mobile_body_rear()
    }
}

private struct GlowSettingsLink: View {
    var body: some View {
        Button(AppStrings.ios_glow_settings_openossettings()) {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
        .frame(minHeight: 44)
    }
}

struct GlowNotice: View {
    let message: String
    let settings: Bool

    var body: some View {
        VStack(spacing: 0) {
            Text(self.message)
                .foregroundStyle(GlowColors.cream)
                .multilineTextAlignment(.center)
                .padding(.top, 12)
                .padding(.bottom, self.settings ? 0 : 12)
            if self.settings { GlowSettingsLink().tint(GlowColors.link) }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .background(GlowColors.notice, in: RoundedRectangle(cornerRadius: 22))
    }
}

private struct GlowPreview: UIViewRepresentable {
    let scene: GlowScene
    let bundle: GlowBundle
    var onVisible: (() -> Void)? = nil
    @Environment(\.colorScheme) private var scheme

    func makeUIView(context: Context) -> GlowStage {
        let view = GlowStage()
        view.isUserInteractionEnabled = false
        view.onVisible = self.onVisible
        self.updateUIView(view, context: context)
        view.show(self.scene, bundle: self.bundle.preview)
        return view
    }

    func updateUIView(_ view: GlowStage, context: Context) {
        view.send(.state(typing: self.scheme == .dark, pill: nil, safe: .zero, keyboard: 0,
                         voice: 1, keys: 0.35, reduced: true))
    }

    static func dismantleUIView(_ view: GlowStage, coordinator: ()) { view.close() }
}

struct GlowSettings: View {
    @Environment(AppConfig.self) private var config
    @Environment(TunnelManager.self) private var tunnel
    @State private var settings = GlowPreferences.load()
    @State private var guide = false
    @State private var saveFailed = false
    @State private var showingDiscardConfirm = false
#if DEBUG
    @State private var visiblePreviews: Set<GlowScene> = []
#endif

    var body: some View {
        Form {
            if let glowSession = self.config.glowSession, glowSession.needsAttention {
                Section {
                    Text(AppStrings.ios_glow_state_sendconflict())
                        .accessibilityIdentifier("glow.settings.sendConflict")
                    Button(AppStrings.ios_migration_offline_action()) {
                        Task { await glowSession.retryAttention() }
                    }
                    .accessibilityIdentifier("glow.settings.retryAttention")
                    Button(AppStrings.ios_app_importremoveaction(), role: .destructive) {
                        self.showingDiscardConfirm = true
                    }
                    .accessibilityIdentifier("glow.settings.discardAttention")
                    .confirmationDialog(
                        SourceVocabulary.onThisPhoneDropConfirmTitle,
                        isPresented: self.$showingDiscardConfirm,
                        titleVisibility: .visible
                    ) {
                        Button(AppStrings.ios_app_importremoveaction(), role: .destructive) {
                            Task { await glowSession.discardAttention() }
                        }
                        .accessibilityIdentifier("glow.settings.discardAttention.confirm")
                        Button(AppStrings.ios_app_importremovecancel(), role: .cancel) {}
                    } message: {
                        Text(AppStrings.ios_app_importremovebodylocal())
                    }
                }
            }
            if self.config.glow.bundle == nil {
                Section {
                    Text(AppStrings.ios_glow_state_notready())
                    if self.tunnel.activeConnection != nil {
                        Button(AppStrings.ios_glow_state_notready_retry()) {
                            self.config.glow.synchronize(config: self.config, tunnel: self.tunnel)
                        }
                    }
                }
            }
            Section(AppStrings.ios_glow_settings_scene_heading()) {
                HStack {
                    self.choice(.stars, AppStrings.ios_glow_settings_scene_stars())
                    self.choice(.garden, AppStrings.ios_glow_settings_scene_garden())
                }
            }
            Section(AppStrings.ios_glow_settings_sensitivity_heading()) {
                HStack {
                    Slider(value: self.$settings.voiceSensitivity, in: 0.5...8, step: 0.1)
                        .accessibilityLabel(AppStrings.ios_glow_settings_sensitivity_heading())
                    Text(self.settings.voiceSensitivity, format: .number.precision(.fractionLength(1))).monospacedDigit()
                }
                Text(AppStrings.ios_glow_settings_sensitivity_help()).font(.footnote)
                if self.settings.voiceSensitivity != 3 {
                    Button(AppStrings.ios_glow_settings_sensitivity_reset()) { self.settings.voiceSensitivity = 3 }
                }
            }
            Section(AppStrings.ios_glow_settings_inputs_heading()) {
                Picker(AppStrings.ios_glow_settings_mic_label(), selection: self.$settings.microphone) {
                    Text(AppStrings.ios_glow_settings_mic_auto()).tag(String?.none)
                    ForEach(AVAudioSession.sharedInstance().availableInputs ?? [], id: \.uid) { input in
                        Text(verbatim: input.portName).tag(Optional(input.uid))
                    }
                }
                if AVAudioApplication.shared.recordPermission == .denied {
                    Text(AppStrings.ios_glow_settings_mic_denied())
                    GlowSettingsLink()
                }
                Picker(AppStrings.ios_glow_settings_cameras_label(), selection: self.layout) {
                    Text(AppStrings.ios_glow_settings_cameras_rear()).tag(Optional(PillCameras.rear))
                    Text(AppStrings.ios_glow_settings_cameras_front()).tag(Optional(PillCameras.front))
                    if AVCaptureMultiCamSession.isMultiCamSupported {
                        Text(AppStrings.ios_glow_settings_cameras_both()).tag(Optional(PillCameras.rearAboveFront))
                    }
                    Text(AppStrings.ios_glow_settings_cameras_off()).tag(PillCameras?.none)
                }
                if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                    Text(AppStrings.ios_glow_settings_cameras_denied())
                    GlowSettingsLink()
                }
            }
            if self.saveFailed {
                Text(AppStrings.ios_glow_settings_savefailed()).foregroundStyle(.secondary)
            }
            Button(AppStrings.ios_glow_settings_guide_button()) { self.guide = true }
        }
        .navigationTitle(AppStrings.ios_glow_settings_title())
        .onChange(of: self.settings) { _, value in self.saveFailed = !value.save() }
        .sheet(isPresented: self.$guide) { GlowGuide { self.guide = false } }
#if DEBUG
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if self.visiblePreviews.count == GlowScene.allCases.count {
                Text("\u{200B}")
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("glow.settings.previewsReady")
            }
        }
#endif
    }

    private var layout: Binding<PillCameras?> {
        Binding(get: {
            self.settings.bubbleMuted ? nil : (self.settings.cameras.split ? .rearAboveFront : self.settings.cameras)
        }, set: { value in
            self.settings.bubbleMuted = value == nil
            if let value { self.settings.cameraLayout = value }
        })
    }

    private func recordPreviewVisible(_ scene: GlowScene) {
#if DEBUG
        self.visiblePreviews.insert(scene)
#endif
    }

    private func choice(_ scene: GlowScene, _ label: String) -> some View {
        let selected = (self.settings.scene ?? .stars) == scene
        let shape = RoundedRectangle(cornerRadius: 16)
        return Button {
            self.settings.scene = scene
        } label: {
            VStack {
                if let bundle = self.config.glow.bundle {
                    GlowPreview(scene: scene, bundle: bundle) {
                        self.recordPreviewVisible(scene)
                    }
                    .frame(maxWidth: .infinity, minHeight: 96)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                HStack {
                    Text(label)
                    if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                }
                .padding(.top, self.config.glow.bundle == nil ? 8 : 0)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? Color.solOrangeAdaptive : .clear, lineWidth: 2))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("glow.settings.scene.\(scene.rawValue)")
    }
}

private struct GlowWindow: UIViewRepresentable {
    let anchor: UIView
    func makeUIView(context: Context) -> UIView { self.anchor }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

private struct GlowScreen: UIViewControllerRepresentable {
    let session: GlowSession
    let library: GlowLibrary
    let observer: ObserverManager
    let home: UIView?
    let revision: UUID
    let dismiss: () -> Void

    func makeUIViewController(context: Context) -> GlowController {
        GlowController(session: self.session, library: self.library, observer: self.observer, home: self.home, dismiss: self.dismiss)
    }

    func updateUIViewController(_ controller: GlowController, context: Context) { controller.refresh() }

    static func dismantleUIViewController(_ controller: GlowController, coordinator: ()) { controller.end() }
}

struct GlowEntry: ViewModifier {
    @Environment(AppConfig.self) private var config
    @Environment(ObserverManager.self) private var observer
    @Environment(\.scenePhase) private var phase
    @State private var anchor = UIView()
    @State private var home: UIView?
    @State private var showing = false
    @State private var pulled = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if GlowFeature.enabled, self.config.journalSendConfirmed, let session = self.config.glowSession,
           self.config.glow.bundle != nil {
            let library = self.config.glow
            content
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top < -12
                } action: { _, pulled in self.pulled = pulled }
                .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { value in
                    let delta = value.translation
                    guard self.pulled, delta.height > abs(delta.width), delta.height >= 76 || value.velocity.height >= 420 else { return }
                    self.open()
                })
                .background {
                    GlowWindow(anchor: self.anchor).allowsHitTesting(false)
                    Button(AppStrings.ios_glow_home_action_a11y(), action: self.open)
                        .keyboardShortcut("g", modifiers: .command)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
                .accessibilityAction(named: AppStrings.ios_glow_home_action_a11y(), self.open)
                .accessibilityHint(AppStrings.ios_glow_home_action_hint_mobile())
                .fullScreenCover(isPresented: self.$showing, onDismiss: { self.home = nil }) {
                    GlowScreen(session: session, library: library, observer: self.observer, home: self.home, revision: library.revision) {
                        self.showing = false
                    }
                    .ignoresSafeArea()
                    .interactiveDismissDisabled()
                }

        } else { content }
    }

    private func open() {
        guard self.phase == .active, !self.showing else { return }
        if UserSettings.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        guard let window = self.anchor.window, window.isKeyWindow else { return }
        self.home = window.snapshotView(afterScreenUpdates: false)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { self.showing = true }
    }
}
