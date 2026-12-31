// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import SwiftUI

private enum GlowColors {
    static let notice = Color(red: 30 / 255, green: 25 / 255, blue: 22 / 255)
    static let cream = Color(red: 252 / 255, green: 243 / 255, blue: 228 / 255)
    static let link = Color(red: 242 / 255, green: 164 / 255, blue: 81 / 255)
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

nonisolated enum GlowAttentionCopy {
    static var deleteAction: String {
        AppStrings.ios_glow_delete_action()
    }

    static func confirmTitle(count: Int) -> String {
        count == 1
            ? AppStrings.ios_glow_remove_title()
            : AppStrings.ios_glow_remove_title_count(count, String(count))
    }

    static func confirmBody(count: Int) -> String {
        AppStrings.ios_glow_remove_body(count)
    }
}

struct GlowSettings: View {
    @Environment(AppConfig.self) private var config
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(TunnelManager.self) private var tunnel
    @State private var settings: GlowPreferences
    /// What this page last read or saved, so an edit writes only what the owner changed here.
    @State private var savedSettings: GlowPreferences
    @State private var guide = false
    @State private var saveFailed = false
    @State private var showingDiscardConfirm = false
    /// The glows the removal question was asked about.
    @State private var discarding: Set<UUID> = []
#if DEBUG
    @State private var visiblePreviews: Set<GlowScene> = []
#endif

    init() {
        let settings = GlowPreferences.load()
        self._settings = State(initialValue: settings)
        self._savedSettings = State(initialValue: settings)
    }

    var body: some View {
        PaneForm {
            if let glowSession = self.config.glowSession, glowSession.needsAttention {
                Section {
                    Text(glowSession.failedCount == 1
                        ? AppStrings.ios_glow_state_sendconflict()
                        : AppStrings.ios_glow_state_sendconflict_count(glowSession.failedCount, String(glowSession.failedCount)))
                        .accessibilityIdentifier("glow.settings.sendConflict")
                    if glowSession.canRetryAttention {
                        Button(AppStrings.ios_migration_offline_action()) {
                            Task { await glowSession.retryAttention() }
                        }
                        .accessibilityIdentifier("glow.settings.retryAttention")
                    }
                    Button(GlowAttentionCopy.deleteAction, role: .destructive) {
                        Task {
                            self.discarding = await glowSession.attentionIDs()
                            self.showingDiscardConfirm = !self.discarding.isEmpty
                        }
                    }
                    .accessibilityIdentifier("glow.settings.discardAttention")
                    .confirmationDialog(
                        GlowAttentionCopy.confirmTitle(count: self.discarding.count),
                        isPresented: self.$showingDiscardConfirm,
                        titleVisibility: .visible
                    ) {
                        Button(GlowAttentionCopy.deleteAction, role: .destructive) {
                            let confirmed = self.discarding
                            Task { await glowSession.discardAttention(confirmed) }
                        }
                        .accessibilityIdentifier("glow.settings.discardAttention.confirm")
                        Button(AppStrings.ios_app_importremovecancel(), role: .cancel) {}
                    } message: {
                        Text(GlowAttentionCopy.confirmBody(count: self.discarding.count))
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
            Section(paneTitle: AppStrings.ios_glow_settings_scene_heading()) {
                // At the largest sizes half the width breaks a name inside a word.
                let row = self.dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                row {
                    self.choice(.stars, AppStrings.ios_glow_settings_scene_stars())
                    self.choice(.garden, AppStrings.ios_glow_settings_scene_garden())
                }
            }
            Section(paneTitle: AppStrings.ios_glow_settings_sensitivity_heading()) {
                HStack {
                    Slider(value: self.$settings.voiceSensitivity, in: 0.5...8, step: 0.1)
                        .tint(.solOrangeAdaptive)
                        .accessibilityLabel(AppStrings.ios_glow_settings_sensitivity_heading())
                    Text(self.settings.voiceSensitivity, format: .number.precision(.fractionLength(1))).monospacedDigit()
                }
                Text(AppStrings.ios_glow_settings_sensitivity_help()).font(.footnote)
                if self.settings.voiceSensitivity != 3 {
                    Button(AppStrings.ios_glow_settings_sensitivity_reset()) { self.settings.voiceSensitivity = 3 }
                }
            }
            Section(paneTitle: AppStrings.ios_glow_settings_inputs_heading()) {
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
                let cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
                if cameraStatus == .denied {
                    Text(AppStrings.ios_glow_settings_cameras_denied())
                    GlowSettingsLink()
                } else if cameraStatus == .restricted {
                    Text(AppStrings.ios_glow_settings_cameras_restricted())
                }
            }
            if self.saveFailed {
                Text(AppStrings.ios_glow_settings_savefailed()).foregroundStyle(.secondary)
            }
            Button(AppStrings.ios_glow_settings_guide_button()) { self.guide = true }
        }
        // Three pages open this one directly, not through `ShellDestinationView`, so it brings the
        // app's surface itself.
        .shellSurface()
        .navigationTitle(AppStrings.ios_glow_settings_title())
        .onChange(of: self.settings) { _, value in
            guard value != self.savedSettings else { return }
            let merged = GlowPreferences.applying(changesFrom: self.savedSettings, to: value, over: GlowPreferences.load())
            self.saveFailed = !merged.save()
            guard !self.saveFailed else { return }
            self.savedSettings = merged
            self.settings = merged
        }
        .onReceive(NotificationCenter.default.publisher(for: GlowPreferences.didChangeNotification)) { _ in
            // An open glow can change these too. An edit still to be saved stays as it is.
            guard self.settings == self.savedSettings else { return }
            self.savedSettings = GlowPreferences.load()
            self.settings = self.savedSettings
        }
        .sheet(isPresented: self.$guide) {
            GlowGuide(context: .replay, controls: self.settings) { self.guide = false }
        }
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
                // At the largest sizes the check would leave the name no room beside it.
                ViewThatFits(in: .horizontal) {
                    HStack { self.name(label, selected: selected) }
                    VStack { self.name(label, selected: selected) }
                }
                .padding(.top, self.config.glow.bundle == nil ? 8 : 0)
                .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            // Stacked, the two would share one height, and the selected one needs more for its check.
            .fixedSize(horizontal: false, vertical: self.dynamicTypeSize.isAccessibilitySize)
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? Color.solOrangeAdaptive : .clear, lineWidth: 2))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("glow.settings.scene.\(scene.rawValue)")
    }

    @ViewBuilder
    private func name(_ label: String, selected: Bool) -> some View {
        Text(label)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
    }
}

struct GlowWindow: UIViewRepresentable {
    let anchor: UIView
    func makeUIView(context: Context) -> UIView { self.anchor }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct GlowScreen: UIViewControllerRepresentable {
    final class Coordinator {
        var onDismantle: (() -> Void)?
        var onSlide: ((CGFloat) -> Void)?
        var onCancelSlide: ((CGFloat) -> Void)?
        var onDismiss: ((GlowDismissReason, CGFloat) -> Void)?
    }

    let stage: GlowStage
    let stagedRevision: UUID?
    let session: GlowSession
    let library: GlowLibrary
    let observer: ObserverManager
    let initialTyping: Bool
    let isShortcutLaunch: Bool
    let isCurtainCleared: Bool
    let revision: UUID
    let onReady: () -> Void
    let onControllerReady: (GlowController) -> Void
    let onSlide: (CGFloat) -> Void
    let onCancelSlide: (CGFloat) -> Void
    let onBubbleVisibilityChanged: (Bool) -> Void
    let onGuideVisibilityChanged: (Bool) -> Void
    let onModeChanged: (Bool) -> Void
    let onStageVisible: () -> Void
    let onStageCover: () -> Void
    let onDismantle: () -> Void
    let dismiss: (GlowDismissReason, CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.onDismantle = self.onDismantle
        coordinator.onSlide = self.onSlide
        coordinator.onCancelSlide = self.onCancelSlide
        coordinator.onDismiss = self.dismiss
        return coordinator
    }

    func makeUIViewController(context: Context) -> GlowController {
        let coordinator = context.coordinator
        let controller = GlowController(
            session: self.session,
            library: self.library,
            observer: self.observer,
            home: nil,
            initialTyping: self.initialTyping,
            isShortcutLaunch: self.isShortcutLaunch,
            onReady: self.onReady,
            stage: self.stage,
            stagedRevision: self.stagedRevision,
            isCurtainCleared: self.isCurtainCleared,
            onSlide: { progress in coordinator.onSlide?(progress) },
            onCancelSlide: { velocity in coordinator.onCancelSlide?(velocity) },
            onBubbleVisibilityChanged: self.onBubbleVisibilityChanged,
            onGuideVisibilityChanged: self.onGuideVisibilityChanged,
            onModeChanged: self.onModeChanged,
            onStageVisible: self.onStageVisible,
            onStageCover: self.onStageCover,
            dismissWithReason: { reason, velocity in coordinator.onDismiss?(reason, velocity) },
            dismiss: { coordinator.onDismiss?(.command, 0) }
        )
        self.onControllerReady(controller)
        return controller
    }

    func updateUIViewController(_ controller: GlowController, context: Context) {
        context.coordinator.onDismantle = self.onDismantle
        context.coordinator.onSlide = self.onSlide
        context.coordinator.onCancelSlide = self.onCancelSlide
        context.coordinator.onDismiss = self.dismiss
        if self.isCurtainCleared {
            controller.notifyCurtainCleared()
        }
        controller.refresh()
    }

    static func dismantleUIViewController(_ controller: GlowController, coordinator: Coordinator) {
        controller.end(reason: .dismantle)
        coordinator.onDismiss = nil
        controller.markHidden()
        let dismantle = coordinator.onDismantle
        coordinator.onDismantle = nil
        dismantle?()
    }
}

@MainActor
final class GlowHostControllerBox {
    private(set) weak var current: GlowController?
    private(set) var currentID: UUID?
    var pendingPullCommit: (mode: GlowStartMode, velocity: CGFloat)?

    func set(_ controller: GlowController, id: UUID) {
        self.current = controller
        self.currentID = id
    }

    func controller(for id: UUID) -> GlowController? {
        guard self.currentID == id else { return nil }
        return self.current
    }

    func clear(matching id: UUID) {
        guard self.currentID == id else { return }
        self.current = nil
        self.currentID = nil
    }

    func clearAll() {
        self.current = nil
        self.currentID = nil
    }
}

struct GlowCoverHost: ViewModifier {
    let isKeyScene: Bool
    let pairingBlocked: Bool
    let hasBlockingPresentation: Bool
    let dismissBlockingPresentations: () -> Void
    let dismissShelfIfOpen: () -> Void
    var dismissDelay: Duration = .milliseconds(450)
    let curtain: GlowCurtainCoordinator
    var isShelfOpen: Bool = false
    var isPullAllowedInShell: Bool = true
    var prefersCrossFade: Bool = false

    @Environment(AppConfig.self) private var config
    @Environment(ObserverManager.self) private var observer
    @Environment(PendingGlowOpenState.self) private var pendingGlowOpen
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var anchor = UIView()
    @State private var controllerBox = GlowHostControllerBox()
    @State private var containerMetrics: GlowContainerMetrics = .zero
    @State private var deferredDismissTask: Task<Void, Never>?
    @State private var unmanagedRetryTask: Task<Void, Never>?
    @State private var unmanagedRetryCount = 0
    /// Incremented by async/escaping closures so `drain()` always runs on SwiftUI's
    /// latest `GlowCoverHost` value snapshot instead of a stale captured `self`.
    @State private var drainTick = 0
    @State private var pullCommitTick = 0

    private static let maxUnmanagedRetries = 4

    static func shouldUseCrossFade(reduceMotion: Bool, prefersCrossFade: Bool) -> Bool {
        reduceMotion || prefersCrossFade
    }

    static func shouldShowCurtainEdge(curtain: GlowCurtainCoordinator, usesCrossFade: Bool) -> Bool {
        !usesCrossFade && (
            curtain.phase == .peeking
                || curtain.isDismissing
                || curtain.isCancellingDismissSlide
                || (curtain.isOpen && (!curtain.isCurtainCleared || curtain.isInteractiveSlide))
        )
    }

    private var usesCrossFade: Bool {
        Self.shouldUseCrossFade(reduceMotion: self.reduceMotion, prefersCrossFade: self.prefersCrossFade)
    }

    private var shouldShowCurtainEdge: Bool {
        Self.shouldShowCurtainEdge(curtain: self.curtain, usesCrossFade: self.usesCrossFade)
    }

    func body(content: Content) -> some View {
        let curtain = self.curtain
        let crossFade = self.usesCrossFade
        let isTranslated = curtain.isCurtainTranslated(usesCrossFade: crossFade)
        let bleedTop = isTranslated ? self.containerMetrics.safeTop : 0
        let bleedBottom = isTranslated ? self.containerMetrics.safeBottom : 0
        ZStack {
            GlowUnderlayRepresentable(curtain: curtain, usesCrossFade: crossFade)
                .ignoresSafeArea(.all)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if let item = curtain.activePresentation {
                if let session = self.config.glowSession {
                    let library = self.config.glow
                    GlowScreen(
                        stage: curtain.stage,
                        stagedRevision: curtain.warmedRevision,
                        session: session,
                        library: library,
                        observer: self.observer,
                        initialTyping: item.initialTyping,
                        isShortcutLaunch: item.isShortcutLaunch,
                        isCurtainCleared: curtain.isCurtainCleared,
                        revision: library.revision,
                        onReady: { self.drainTick &+= 1 },
                        onControllerReady: { controller in
                            if curtain.activePresentation?.id == item.id {
                                self.controllerBox.set(controller, id: item.id)
                            }
                        },
                        onSlide: { progress in
                            curtain.updateDismissSlide(progress: progress, usesCrossFade: self.usesCrossFade)
                        },
                        onCancelSlide: { velocity in
                            curtain.cancelDismissSlide(velocity: velocity, usesCrossFade: self.usesCrossFade)
                        },
                        onBubbleVisibilityChanged: { visible in
                            curtain.setControllerBubbleVisible(visible)
                        },
                        onGuideVisibilityChanged: { showing in
                            curtain.setShowingGuide(showing)
                        },
                        onModeChanged: { typing in
                            curtain.setTyping(typing)
                        },
                        onStageVisible: {
                            curtain.setStageVisible(true)
                        },
                        onStageCover: {
                            curtain.setStageVisible(false)
                        },
                        onDismantle: {
                            self.pendingGlowOpen.clearCoverPresented(matching: item.id)
                        }
                    ) { reason, velocity in
                        self.handleDismiss(id: item.id, reason: reason, velocity: velocity)
                    }
                    .id(item.id)
                    .ignoresSafeArea(.all)
                    .allowsHitTesting(curtain.isOpen)
                } else {
                    Color.clear
                        .onAppear {
                            self.handleDismiss(id: item.id, reason: .unlinked, velocity: 0)
                        }
                }
            }

            content
                .environment(curtain)
                .background {
                    Color.deckGround
                        .padding(EdgeInsets(top: -bleedTop, leading: 0, bottom: -bleedBottom, trailing: 0))
                        .ignoresSafeArea()
                }
                .overlay(alignment: .top) {
                    if self.shouldShowCurtainEdge {
                        GlowCurtainEdge()
                            .offset(y: -self.containerMetrics.safeTop)
                    }
                }
                .environment(\.sunArcVerticalOffset, crossFade ? 0 : curtain.offset)
                .environment(\.sunArcCurtainBleedTop, bleedTop)
                .environment(\.sunArcCurtainBleedBottom, bleedBottom)
                .modifier(GlowCurtainTranslationEffect(offsetY: crossFade ? 0 : curtain.offset))
                .opacity(crossFade ? (curtain.isOpen ? 0 : 1) : (curtain.isHomeHiddenOffscreen ? 0 : 1))
                .allowsHitTesting(curtain.allowsHomeHitTesting)
                // Do not attach `.accessibilityHidden(curtain.isFullyOpen)` here: passing `false`
                // on an ancestor overrides child `.accessibilityHidden(true)` on the shell scrim.
                // `RootShellView` hides shell columns directly and `GlowController` is AX-modal.
        }
        .background {
            GlowWindow(anchor: self.anchor).allowsHitTesting(false)
            Color.clear
                .onGeometryChange(for: GlowContainerMetrics.self) { proxy in
                    GlowCurtainMath.containerMetrics(
                        safeAreaSize: proxy.size,
                        safeAreaInsets: proxy.safeAreaInsets,
                        layoutDirection: self.layoutDirection
                    )
                } action: { metrics in
                    self.containerMetrics = metrics
                    self.syncCurtain(metricsOverride: metrics)
                }
                .ignoresSafeArea(.keyboard)
        }
        .statusBarHidden(curtain.hidesStatusBar)
        .persistentSystemOverlays(curtain.isFullyOpen && !curtain.isTyping ? .hidden : .automatic)
        .onAppear {
            self.syncCurtain()
            self.drain()
        }
        .onDisappear {
            self.cancelPendingTimers()
            self.curtain.teardown()
            self.controllerBox.clearAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: GlowPreferences.didChangeNotification)) { _ in
            self.curtain.handlePreferencesChanged()
        }
        .onChange(of: self.pendingGlowOpen.request) { _, request in
            if request == nil {
                self.cancelPendingTimers()
            } else {
                self.unmanagedRetryCount = 0
                self.drain()
            }
            self.syncCurtain()
        }
        .onChange(of: self.pendingGlowOpen.isCoverPresented) { _, _ in self.syncCurtain() }
        .onChange(of: self.isKeyScene) { _, _ in
            self.syncCurtain()
            self.drain()
        }
        .onChange(of: self.phase) { _, newPhase in
            if newPhase == .background {
                self.cancelPendingTimers()
                self.controllerBox.current?.end(reason: .backgrounded)
                self.controllerBox.current?.markHidden()
            }
            self.syncCurtain()
            if newPhase != .background {
                self.drain()
            }
        }
        .onChange(of: self.pairingBlocked) { _, _ in
            self.syncCurtain()
            self.drain()
        }
        .onChange(of: self.hasBlockingPresentation) { _, blocked in
            if blocked {
                self.dismissForCoveringPresentation()
            }
            self.syncCurtain()
            self.drain()
        }
        .onChange(of: self.isShelfOpen) { _, open in
            if open {
                self.dismissForCoveringPresentation()
            }
            self.syncCurtain()
        }
        .onChange(of: self.isPullAllowedInShell) { _, _ in self.syncCurtain() }
        .onChange(of: self.config.glow.bundle != nil) { _, _ in
            self.syncCurtain()
            self.drain()
        }
        .onChange(of: self.config.glow.revision) { _, _ in self.syncCurtain() }
        .onChange(of: self.config.journalSendConfirmed) { _, _ in
            self.syncCurtain()
            self.drain()
        }
        .onChange(of: self.drainTick) { _, _ in
            self.syncCurtain()
            self.drain()
        }
        .onChange(of: self.pullCommitTick) { _, _ in
            guard let pending = self.controllerBox.pendingPullCommit else { return }
            self.controllerBox.pendingPullCommit = nil
            self.commitFromPullDown(mode: pending.mode, velocity: pending.velocity)
        }
    }

    private var isGlowReady: Bool {
        GlowFeature.enabled
            && self.config.journalSendConfirmed
            && self.config.glowSession != nil
            && self.config.glow.bundle != nil
    }

    private func syncCurtain(metricsOverride: GlowContainerMetrics? = nil) {
        let curtain = self.curtain
        let box = self.controllerBox
        let pendingGlowOpen = self.pendingGlowOpen
        curtain.onPullDownCommit = { mode, velocity in
            box.pendingPullCommit = (mode, velocity)
            self.pullCommitTick &+= 1
        }
        curtain.onForceEnd = { reason in
            box.current?.end(reason: reason)
        }
        curtain.onClearPresentation = { clearedID in
            box.clear(matching: clearedID)
            pendingGlowOpen.clearCoverPresented(matching: clearedID)
        }
        curtain.isPullBlocked = self.pairingBlocked
            || self.hasBlockingPresentation
            || !self.isGlowReady
            || !self.isKeyScene
            || self.phase != .active
            || self.isShelfOpen
            || !self.isPullAllowedInShell
            || self.pendingGlowOpen.isCoverPresented
        let isForegroundActive = self.phase == .active
            && (self.anchor.window?.windowScene?.activationState ?? .foregroundActive) == .foregroundActive
        curtain.syncEnvironment(GlowCurtainEnvironment(
            isGlowReady: self.isGlowReady,
            isSceneActive: self.phase == .active,
            isBackground: self.phase == .background,
            isKeyScene: self.isKeyScene,
            isShelfOpen: self.isShelfOpen,
            hasBlockingPresentation: self.hasBlockingPresentation,
            bundle: self.config.glow.bundle,
            revision: self.config.glow.revision,
            containerMetrics: metricsOverride ?? self.containerMetrics,
            isForegroundActiveForCommit: isForegroundActive
        ))
    }

    private func dismissForCoveringPresentation() {
        let curtain = self.curtain
        if curtain.phase == .peeking {
            curtain.cancelPeek(usesCrossFade: self.usesCrossFade)
        } else if curtain.isOpen {
            self.controllerBox.current?.end(reason: .deactivated)
            if case .open(let id) = curtain.phase {
                self.handleDismiss(id: id, reason: .deactivated, velocity: 0)
            }
        }
    }

    static func dispatchDismiss(
        id: UUID,
        reason: GlowDismissReason,
        velocity: CGFloat,
        curtain: GlowCurtainCoordinator,
        box: GlowHostControllerBox,
        pendingGlowOpen: PendingGlowOpenState,
        usesCrossFade: Bool,
        onComplete: @escaping () -> Void
    ) {
        let controller = box.controller(for: id)
        curtain.beginDismiss(
            id: id,
            reason: reason,
            velocity: velocity,
            usesCrossFade: usesCrossFade,
            markCovered: { [weak controller] in
                controller?.markCovered()
            },
            waitForHidden: { [weak controller] in
                await controller?.waitUntilHidden()
            },
            onClearPresentation: { clearedID in
                pendingGlowOpen.clearCoverPresented(matching: clearedID)
            },
            onComplete: { completedID in
                box.clear(matching: completedID)
                onComplete()
            }
        )
    }

    private func handleDismiss(id: UUID, reason: GlowDismissReason, velocity: CGFloat) {
        Self.dispatchDismiss(
            id: id,
            reason: reason,
            velocity: velocity,
            curtain: self.curtain,
            box: self.controllerBox,
            pendingGlowOpen: self.pendingGlowOpen,
            usesCrossFade: self.usesCrossFade,
            onComplete: { self.drainTick &+= 1 }
        )
    }

    private func commitFromPullDown(mode: GlowStartMode, velocity: CGFloat) {
        let curtain = self.curtain
        let isActive = self.phase == .active
        let hasActiveController = GlowController.current != nil
        let isCoverPresented = curtain.isOpen || self.pendingGlowOpen.isCoverPresented
        let rootPresented = self.anchor.window?.rootViewController?.presentedViewController != nil
        let hasUnmanagedPresentedController = rootPresented
            && !self.hasBlockingPresentation
            && !isCoverPresented
            && !curtain.isDismissing
        let action = GlowForegroundRouting.decide(
            isActive: isActive,
            isKeyScene: self.isKeyScene,
            isCoverPresented: isCoverPresented,
            isCoverDismissing: curtain.isDismissing,
            deferredDismissInFlight: self.deferredDismissTask != nil,
            pairingBlocked: self.pairingBlocked,
            isGlowReady: self.isGlowReady,
            hasActiveGlowController: hasActiveController,
            hasBlockingPresentation: self.hasBlockingPresentation,
            hasUnmanagedPresentedController: hasUnmanagedPresentedController
        )
        guard action == .presentNow,
              !self.isShelfOpen,
              self.isPullAllowedInShell,
              let window = self.anchor.window, window.isKeyWindow else {
            curtain.cancelPeek(usesCrossFade: self.usesCrossFade)
            return
        }
        let id = UUID()
        self.pendingGlowOpen.markCoverPresented(id)
        curtain.commitOpen(
            id: id,
            mode: mode,
            isShortcut: false,
            velocity: velocity,
            usesCrossFade: self.usesCrossFade
        )
    }

    private func cancelPendingTimers() {
        self.deferredDismissTask?.cancel()
        self.deferredDismissTask = nil
        self.unmanagedRetryTask?.cancel()
        self.unmanagedRetryTask = nil
        self.unmanagedRetryCount = 0
    }

    private func drain() {
        guard let request = self.pendingGlowOpen.request else { return }
        let curtain = self.curtain
        let isActive = self.phase == .active
        let hasActiveController = GlowController.current != nil
        let isCoverPresented = curtain.isOpen || self.pendingGlowOpen.isCoverPresented
        let rootPresented = self.anchor.window?.rootViewController?.presentedViewController != nil
        let hasUnmanagedPresentedController = rootPresented
            && !self.hasBlockingPresentation
            && !isCoverPresented
            && !curtain.isDismissing
        let action = GlowForegroundRouting.decide(
            isActive: isActive,
            isKeyScene: self.isKeyScene,
            isCoverPresented: isCoverPresented,
            isCoverDismissing: curtain.isDismissing,
            deferredDismissInFlight: self.deferredDismissTask != nil,
            pairingBlocked: self.pairingBlocked,
            isGlowReady: self.isGlowReady,
            hasActiveGlowController: hasActiveController,
            hasBlockingPresentation: self.hasBlockingPresentation,
            hasUnmanagedPresentedController: hasUnmanagedPresentedController
        )
        switch action {
        case .wait:
            if hasUnmanagedPresentedController, isActive, self.isKeyScene,
               self.deferredDismissTask == nil, !curtain.isDismissing, !isCoverPresented {
                if self.unmanagedRetryCount >= Self.maxUnmanagedRetries {
                    self.cancelPendingTimers()
                    _ = self.pendingGlowOpen.consume(matching: request.id)
                } else if self.unmanagedRetryTask == nil {
                    self.unmanagedRetryCount += 1
                    self.unmanagedRetryTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        guard !Task.isCancelled else { return }
                        self.unmanagedRetryTask = nil
                        self.drainTick &+= 1
                    }
                }
            }
        case .drop:
            self.cancelPendingTimers()
            _ = self.pendingGlowOpen.consume(matching: request.id)
        case .switchActiveMode:
            self.cancelPendingTimers()
            guard let consumed = self.pendingGlowOpen.consume(matching: request.id) else { return }
            GlowController.current?.applyRequestedMode(typing: consumed.mode == .keyboard)
        case .dismissAndDefer:
            self.unmanagedRetryTask?.cancel()
            self.unmanagedRetryTask = nil
            self.unmanagedRetryCount = 0
            self.dismissBlockingPresentations()
            self.deferredDismissTask?.cancel()
            let delay = self.dismissDelay
            self.deferredDismissTask = Task { @MainActor in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self.deferredDismissTask = nil
                self.drainTick &+= 1
            }
        case .presentNow:
            guard let window = self.anchor.window, window.isKeyWindow else { return }
            guard let consumed = self.pendingGlowOpen.consume(matching: request.id) else { return }
            self.cancelPendingTimers()
            self.dismissShelfIfOpen()
            self.pendingGlowOpen.markCoverPresented(consumed.id)
            curtain.commitOpen(
                id: consumed.id,
                mode: consumed.mode,
                isShortcut: consumed.isShortcut,
                velocity: 0,
                usesCrossFade: self.usesCrossFade
            )
        }
    }
}

struct GlowEntry: ViewModifier {
    @Environment(AppConfig.self) private var config
    @Environment(PendingGlowOpenState.self) private var pendingGlowOpen: PendingGlowOpenState?
    @Environment(\.scenePhase) private var phase
    @State private var anchor = UIView()

    @ViewBuilder
    func body(content: Content) -> some View {
        if GlowFeature.enabled, self.config.journalSendConfirmed, self.config.glowSession != nil,
           self.config.glow.bundle != nil {
            content
                .background {
                    GlowWindow(anchor: self.anchor).allowsHitTesting(false)
                    Button(AppStrings.ios_glow_home_action_a11y(), action: self.open)
                        .keyboardShortcut("g", modifiers: .command)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
                .accessibilityAction(named: AppStrings.ios_glow_home_action_a11y(), self.open)
                .accessibilityHint(AppStrings.ios_glow_home_action_hint_mobile())
        } else { content }
    }

    private func open() {
        guard self.phase == .active, let pendingGlowOpen = self.pendingGlowOpen,
              !pendingGlowOpen.isCoverPresented,
              let window = self.anchor.window, window.isKeyWindow else { return }
        if UserSettings.haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        pendingGlowOpen.enqueue(mode: GlowPreferences.load().preferredMode, isShortcut: false)
    }
}
