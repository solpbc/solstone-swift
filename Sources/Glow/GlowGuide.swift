// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import SwiftUI
import UIKit

nonisolated enum GlowGuideContext: Equatable, Hashable, Sendable {
    case firstUse
    case replay
}

nonisolated struct GlowGuideTile: Identifiable, Equatable, Sendable {
    let scene: GlowGuideScene
    let title: String
    let caption: String
    let camera: GlowGuideCamera
    let isPad: Bool

    var id: GlowGuideScene { self.scene }
}

nonisolated struct GlowGuideModel: Equatable, Sendable {
    let isPad: Bool
    let supportsDualCamera: Bool
    let camera: GlowGuideCamera
    let title: String
    let lead: String
    let access: GlowGuideAccess
    let tiles: [GlowGuideTile]
    let footerLines: [String]
    let cta: String
    let pauseLabel: String
    let playLabel: String
    let micOnLabel: String
    let micMutedLabel: String

    @MainActor
    static func cameraState(controls: GlowPreferences, supportsDualCamera: Bool) -> GlowGuideCamera {
        if controls.bubbleMuted { return .off }
        if supportsDualCamera && controls.cameras.split { return .both }
        return controls.cameras.primaryFront ? .front : .rear
    }

    init(
        isPad: Bool, supportsDualCamera: Bool, camera setting: GlowGuideCamera,
        microphoneDenied: Bool = false, cameraAccess: AVAuthorizationStatus = .authorized
    ) {
        let cameraBlocked = cameraAccess == .denied || cameraAccess == .restricted
        let camera: GlowGuideCamera = cameraBlocked ? .off : setting
        self.access = GlowGuideAccess(microphoneDenied: microphoneDenied, cameraBlocked: cameraBlocked)
        self.isPad = isPad
        self.supportsDualCamera = supportsDualCamera
        self.camera = camera
        self.title = AppStrings.ios_glow_guide_mobile_title()
        self.cta = AppStrings.ios_glow_guide_mobile_cta()
        self.pauseLabel = AppStrings.ios_glow_guide_motion_pause_a11y()
        self.playLabel = AppStrings.ios_glow_guide_motion_play_a11y()
        self.micOnLabel = AppStrings.ios_glow_guide_mic_on_a11y()
        self.micMutedLabel = AppStrings.ios_glow_guide_mic_muted_a11y()

        if microphoneDenied {
            if cameraBlocked {
                self.lead = AppStrings.ios_glow_guide_mobile_body_typingonly()
            } else if camera == .off {
                self.lead = AppStrings.ios_glow_guide_mobile_body_micdeniedcamerasoff()
            } else {
                self.lead = AppStrings.ios_glow_guide_mobile_body_micdenied()
            }
        } else if cameraBlocked {
            let reason = cameraAccess == .restricted
                ? AppStrings.ios_glow_settings_cameras_restricted()
                : AppStrings.ios_glow_settings_cameras_denied()
            self.lead = AppStrings.ios_glow_guide_mobile_body_camerasoff() + "\n" + reason
        } else {
            self.lead = switch camera {
            case .front: AppStrings.ios_glow_guide_mobile_body_front()
            case .rear: AppStrings.ios_glow_guide_mobile_body_rear()
            case .both: AppStrings.ios_glow_guide_mobile_body_both()
            case .off: AppStrings.ios_glow_guide_mobile_body_camerasoff()
            }
        }

        let openTile = GlowGuideTile(
            scene: isPad ? .openIpad : .openPhone,
            title: AppStrings.ios_glow_guide_tile_open_title(),
            caption: isPad
                ? AppStrings.ios_glow_guide_tile_open_caption_ipad()
                : AppStrings.ios_glow_guide_tile_open_caption_iphone(),
            camera: camera,
            isPad: isPad
        )
        let modeTile = GlowGuideTile(
            scene: .modeMobile,
            title: AppStrings.ios_glow_guide_tile_mode_title(),
            caption: AppStrings.ios_glow_guide_tile_mode_caption_ios(),
            camera: camera,
            isPad: isPad
        )
        let finishTile = GlowGuideTile(
            scene: .closePhone,
            title: AppStrings.ios_glow_guide_tile_finish_title(),
            caption: isPad
                ? AppStrings.ios_glow_guide_tile_finish_caption_ipad()
                : AppStrings.ios_glow_guide_tile_finish_caption_iphone(),
            camera: camera,
            isPad: isPad
        )

        if camera == .off {
            self.tiles = [
                openTile,
                modeTile,
                GlowGuideTile(
                    scene: .camOpenOff,
                    title: AppStrings.ios_glow_guide_tile_cameraon_title(),
                    caption: AppStrings.ios_glow_guide_tile_cameraon_caption(),
                    camera: .off,
                    isPad: isPad
                ),
                finishTile,
            ]
        } else {
            self.tiles = [
                openTile,
                modeTile,
                GlowGuideTile(
                    scene: supportsDualCamera ? .camSwitchDual : .camSwitchSingle,
                    title: AppStrings.ios_glow_guide_tile_cameraswitch_title(),
                    caption: supportsDualCamera
                        ? AppStrings.ios_glow_guide_tile_cameraswitch_caption_dual()
                        : AppStrings.ios_glow_guide_tile_cameraswitch_caption_single(),
                    camera: camera,
                    isPad: isPad
                ),
                GlowGuideTile(
                    scene: .camMove,
                    title: AppStrings.ios_glow_guide_tile_cameramove_title(),
                    caption: AppStrings.ios_glow_guide_tile_cameramove_caption(),
                    camera: camera,
                    isPad: isPad
                ),
                GlowGuideTile(
                    scene: .camPinch,
                    title: AppStrings.ios_glow_guide_tile_cameraresize_title(),
                    caption: AppStrings.ios_glow_guide_tile_cameraresize_caption(),
                    camera: camera,
                    isPad: isPad
                ),
                finishTile,
            ]
        }

        var footer = [
            isPad
                ? AppStrings.ios_glow_guide_footer_shortcuts_ipad()
                : AppStrings.ios_glow_guide_footer_shortcuts_iphone(),
        ]
        // The drag-and-pinch reminder is only true of a camera the owner can turn on.
        if camera == .off && !cameraBlocked {
            footer.append(AppStrings.ios_glow_guide_footer_camerasoff())
        }
        footer.append(AppStrings.ios_glow_guide_footer_ios())
        self.footerLines = footer
    }
}

nonisolated enum GlowGuideLayout {
    static let padThreeColumnMinWidth: CGFloat = 560
    static let phoneFirstUseMaxWidth: CGFloat = 356
    static let phoneFirstUseHorizontalMargin: CGFloat = 32
    static let padMaxWidth: CGFloat = 680
    static let padHorizontalMargin: CGFloat = 48
    static let tileGap: CGFloat = 10

    static func columnCount(isPad: Bool, width: CGFloat, tileCount: Int) -> Int {
        isPad && width > self.padThreeColumnMinWidth && tileCount >= 5 ? 3 : 2
    }

    static func firstUseMaxWidth(isPad: Bool, containerWidth: CGFloat) -> CGFloat {
        if isPad {
            return min(self.padMaxWidth, max(0, containerWidth - self.padHorizontalMargin))
        }
        return min(self.phoneFirstUseMaxWidth, max(0, containerWidth - self.phoneFirstUseHorizontalMargin))
    }

    static func stageHeight(isPad: Bool) -> CGFloat {
        isPad ? 118 : 98
    }
}

nonisolated struct GlowGuidePlayback: Equatable, Sendable {
    static let initialMountOffsetFraction: Double = 0.12
    static let maxFrameDelta: Double = 0.080

    var activeIndex: Int
    var userPaused: Bool
    var elapsed: Double

    init(context: GlowGuideContext, tiles: [GlowGuideTile]) {
        let desired = context == .firstUse ? 1 : 0
        self.activeIndex = desired < tiles.count ? desired : 0
        self.userPaused = false
        if tiles.indices.contains(self.activeIndex) {
            self.elapsed = tiles[self.activeIndex].scene.duration * Self.initialMountOffsetFraction
        } else {
            self.elapsed = 0
        }
    }

    func isPlaying(reduceMotion: Bool, scenePhase: ScenePhase, visible: Bool) -> Bool {
        !reduceMotion && !self.userPaused && scenePhase == .active && visible
    }

    func isStatic(for index: Int, reduceMotion: Bool) -> Bool {
        reduceMotion || index != self.activeIndex
    }

    mutating func selectTile(_ index: Int, tiles: [GlowGuideTile], reduceMotion: Bool) {
        guard tiles.indices.contains(index) else { return }
        self.activeIndex = index
        if !reduceMotion {
            self.userPaused = false
        }
        self.elapsed = 0
    }

    mutating func hoverTile(_ index: Int, isHovering: Bool, tiles: [GlowGuideTile]) {
        guard isHovering, tiles.indices.contains(index) else { return }
        if self.activeIndex != index {
            self.activeIndex = index
            self.elapsed = 0
        }
    }

    mutating func togglePause(reduceMotion: Bool, currentElapsed: Double? = nil) {
        guard !reduceMotion else { return }
        if let currentElapsed, currentElapsed.isFinite {
            self.elapsed = max(0, currentElapsed)
        }
        self.userPaused.toggle()
    }

    /// Reconciles `activeIndex` against an updated tile list (e.g. after a settings change).
    /// Returns `true` and resets `elapsed` to `0` only when the index was clamped or the active
    /// tile's scene changed, leaving unrelated preference changes uninterrupted.
    @discardableResult
    mutating func reconcile(from previousTiles: [GlowGuideTile], to updatedTiles: [GlowGuideTile]) -> Bool {
        let previousIndex = self.activeIndex
        let previousScene = previousTiles.indices.contains(previousIndex) ? previousTiles[previousIndex].scene : nil
        if updatedTiles.isEmpty {
            self.activeIndex = 0
            if previousIndex != 0 || previousScene != nil {
                self.elapsed = 0
                return true
            }
            return false
        }
        if self.activeIndex >= updatedTiles.count {
            self.activeIndex = 0
        }
        let updatedScene = updatedTiles[self.activeIndex].scene
        if self.activeIndex != previousIndex || updatedScene != previousScene {
            self.elapsed = 0
            return true
        }
        return false
    }

    func normalizedTime(for index: Int, tiles: [GlowGuideTile]) -> Double {
        guard index == self.activeIndex, tiles.indices.contains(index) else { return 0 }
        let duration = tiles[index].scene.duration
        guard duration > 0, duration.isFinite else { return 0 }
        return GlowGuideTiming.clamp(self.elapsed / duration, 0, 1)
    }

    /// Accessibility mic-state snapshot for the mode-switch tile.
    /// Static/resting renders show the microphone on; when user-paused mid-loop on a night frame,
    /// reports muted without causing per-frame accessibility churn while actively playing.
    func isModeMobileMicMuted(tiles: [GlowGuideTile], reduceMotion: Bool) -> Bool {
        guard !reduceMotion, self.userPaused, tiles.indices.contains(self.activeIndex) else {
            return false
        }
        guard tiles[self.activeIndex].scene == .modeMobile else { return false }
        let t = self.normalizedTime(for: self.activeIndex, tiles: tiles)
        return GlowGuideTiming.isModeMobileNight(t: t)
    }
}

/// Non-observed frame clock driven strictly by `TimelineView`'s `Date` so drawing ticks
/// never mutate SwiftUI `@State` during view updates or invalidate the enclosing hierarchy.
@MainActor
final class GlowGuideClock {
    private(set) var elapsed: Double
    private var lastDate: Date?

    init(elapsed: Double = 0) {
        self.elapsed = max(0, elapsed.isFinite ? elapsed : 0)
    }

    func reset(to elapsed: Double) {
        self.elapsed = max(0, elapsed.isFinite ? elapsed : 0)
        self.lastDate = nil
    }

    func pause() {
        self.lastDate = nil
    }

    func tick(at date: Date, isPlaying: Bool, duration: Double) -> Double {
        guard duration > 0, duration.isFinite else {
            self.lastDate = nil
            return 0
        }
        guard isPlaying else {
            self.lastDate = nil
            return GlowGuideTiming.clamp(self.elapsed / duration, 0, 1)
        }
        if let previous = self.lastDate {
            let raw = date.timeIntervalSince(previous)
            if raw > 0 {
                let dt = min(raw, GlowGuidePlayback.maxFrameDelta)
                self.elapsed = (self.elapsed + dt).truncatingRemainder(dividingBy: duration)
            }
        }
        self.lastDate = date
        return GlowGuideTiming.clamp(self.elapsed / duration, 0, 1)
    }
}

private enum GlowGuideColors {
    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor {
        UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }

    /// Card and unified phone/iPad replay sheet surface (`#FEFCF8` light / `#2B231C` dark).
    static let bg = adaptive(light: UIColor(Color.solCreamBright), dark: rgb(43, 35, 28))
    /// Tile background and pause disc fill (`#F4EBD9` light / `#221C19` dark).
    static let stage = adaptive(light: rgb(244, 235, 217), dark: rgb(34, 28, 25))
    /// Primary text (`#1A1A1A` light / `#FCF3E4` dark).
    static let ink = adaptive(light: UIColor(Color.inkOnBrand), dark: UIColor(Color.solCream))
    /// Lead paragraph, tile caption, and pause glyph (`#5B5246` light / `#D0C6B8` dark).
    static let soft = Color.inkSoft
    /// Shared footer lines (`#6E6453` light / `#B0A699` dark).
    static let faint = adaptive(light: rgb(110, 100, 83), dark: rgb(176, 166, 153))
    /// Resting tile border (`#ECE3D0` light / `#403830` dark).
    static let line = adaptive(light: rgb(236, 227, 208), dark: rgb(64, 56, 48))
    /// Card hairline, sheet top hairline, and pause disc border (`#DFD2B8` light / `#514840` dark).
    static let line2 = adaptive(light: rgb(223, 210, 184), dark: rgb(81, 72, 64))
    /// Primary CTA fill (`#E8913A`) and hover/pressed fill (`#DB8330`).
    static let accent = Color.solOrange
    static let accentHover = Color(red: 219 / 255, green: 131 / 255, blue: 48 / 255)
    /// Active/hovered tile border and focus ring (`#B06A1A` light / `#F2A451` dark).
    static let accentLine = Color.solOrangeAdaptive
    /// Primary CTA ink (always `#1A1A1A` on `#E8913A`).
    static let ctaInk = Color.inkOnBrand
}

/// Solid opaque press/hover styling (`#DB8330`) matching the guide surface tokens rather than
/// translucency over dark cards.
private struct GlowGuidePrimaryButtonStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(GlowGuideColors.ctaInk)
            .background(
                Capsule().fill(
                    (configuration.isPressed || self.isHovered)
                        ? GlowGuideColors.accentHover
                        : GlowGuideColors.accent
                )
            )
            .contentShape(Capsule())
            .onHover { self.isHovered = $0 }
    }
}

private struct GlowGuideActiveStage: View {
    let tile: GlowGuideTile
    let access: GlowGuideAccess
    let playing: Bool
    let clock: GlowGuideClock
    let dark: Bool

    var body: some View {
        TimelineView(.animation(paused: !self.playing)) { timeline in
            Canvas { context, size in
                let t = self.clock.tick(at: timeline.date, isPlaying: self.playing, duration: self.tile.scene.duration)
                GlowGuideArtwork.draw(
                    scene: self.tile.scene,
                    in: &context,
                    size: size,
                    t: t,
                    isStatic: false,
                    isPad: self.tile.isPad,
                    camera: self.tile.camera,
                    access: self.access,
                    dark: self.dark
                )
            }
        }
    }
}

struct GlowGuide: View {
    let context: GlowGuideContext
    let controls: GlowPreferences
    let supportsDualCamera: Bool
    let isPad: Bool
    let accept: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @ScaledMetric(relativeTo: .title3) private var titleSize: CGFloat = 20
    @ScaledMetric(relativeTo: .footnote) private var leadSize: CGFloat = 13.5
    @ScaledMetric(relativeTo: .footnote) private var tileTitleSize: CGFloat = 13
    @ScaledMetric(relativeTo: .caption) private var tileCaptionSize: CGFloat = 12
    @ScaledMetric(relativeTo: .caption) private var footerSize: CGFloat = 12
    @ScaledMetric(relativeTo: .headline) private var ctaSize: CGFloat = 16

    @State private var playback: GlowGuidePlayback
    @State private var clock: GlowGuideClock
    @State private var hoveredIndex: Int?
    @State private var replayWidth: CGFloat?
    @State private var headerHeight: CGFloat = 0
    @State private var bodyHeight: CGFloat = 0
    @State private var ctaHeight: CGFloat = 0
    @State private var safeAreaBottom: CGFloat = 0
    @State private var isVisible = false
    @FocusState private var focusedTile: Int?

    init(
        context: GlowGuideContext,
        controls: GlowPreferences = GlowPreferences.load(),
        supportsDualCamera: Bool = AVCaptureMultiCamSession.isMultiCamSupported,
        isPad: Bool = UIDevice.current.userInterfaceIdiom == .pad,
        accept: @escaping () -> Void
    ) {
        self.context = context
        self.controls = controls
        self.supportsDualCamera = supportsDualCamera
        self.isPad = isPad
        self.accept = accept
        let camera = GlowGuideModel.cameraState(controls: controls, supportsDualCamera: supportsDualCamera)
        let model = GlowGuideModel(isPad: isPad, supportsDualCamera: supportsDualCamera, camera: camera)
        let initialPlayback = GlowGuidePlayback(context: context, tiles: model.tiles)
        self._playback = State(initialValue: initialPlayback)
        self._clock = State(initialValue: GlowGuideClock(elapsed: initialPlayback.elapsed))
    }

    private var model: GlowGuideModel {
        let camera = GlowGuideModel.cameraState(controls: self.controls, supportsDualCamera: self.supportsDualCamera)
        return GlowGuideModel(
            isPad: self.isPad, supportsDualCamera: self.supportsDualCamera, camera: camera,
            microphoneDenied: AVAudioApplication.shared.recordPermission == .denied,
            cameraAccess: AVCaptureDevice.authorizationStatus(for: .video)
        )
    }

    private var isPlaying: Bool {
        self.playback.isPlaying(reduceMotion: self.reduceMotion, scenePhase: self.scenePhase, visible: self.isVisible)
    }

    var body: some View {
        let model = self.model
        Group {
            switch self.context {
            case .firstUse:
                self.firstUseBody(model: model)
            case .replay:
                if self.isPad {
                    self.padReplayBody(model: model)
                } else {
                    self.phoneReplayBody(model: model)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("glow.guide")
        .onAppear { self.isVisible = true }
        .onDisappear {
            self.isVisible = false
            self.clock.pause()
        }
        .onChange(of: self.scenePhase) { _, phase in
            if phase != .active { self.clock.pause() }
        }
        .onChange(of: self.reduceMotion) { _, reduced in
            if reduced { self.clock.pause() }
        }
        .onChange(of: model.tiles) { previous, current in
            if self.playback.reconcile(from: previous, to: current) {
                self.clock.reset(to: 0)
            }
        }
    }

    private func firstUseBody(model: GlowGuideModel) -> some View {
        GeometryReader { proxy in
            let cardWidth = GlowGuideLayout.firstUseMaxWidth(isPad: self.isPad, containerWidth: proxy.size.width)
            let radius: CGFloat = self.isPad ? 18 : 24
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            self.guideColumn(
                model: model,
                availableWidth: cardWidth,
                topPad: self.isPad ? 22 : 20,
                horizontalPad: self.isPad ? 24 : 18,
                bottomPad: self.isPad ? 20 : 18
            )
            .frame(width: cardWidth)
            .background(GlowGuideColors.bg, in: shape)
            .overlay(shape.strokeBorder(GlowGuideColors.line2, lineWidth: 1))
            .padding(.vertical, self.isPad ? 24 : 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    private func phoneReplayBody(model: GlowGuideModel) -> some View {
        let width = self.replayWidth ?? GlowGuideLayout.phoneFirstUseMaxWidth
        return self.guideColumn(
            model: model,
            availableWidth: width,
            topPad: 14,
            horizontalPad: 20,
            bottomPad: 24
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .top) {
            UnevenRoundedRectangle(
                topLeadingRadius: 24,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 24,
                style: .continuous
            )
            .strokeBorder(GlowGuideColors.line2, lineWidth: 1)
            .frame(height: 48)
            .mask(alignment: .top) { Rectangle().frame(height: 24) }
            .allowsHitTesting(false)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measured in
            if measured > 0 { self.replayWidth = measured }
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { inset in
            self.safeAreaBottom = inset
        }
        .presentationDetents(self.phoneReplayDetents)
        .presentationBackground(GlowGuideColors.bg)
        .presentationCornerRadius(24)
        .presentationDragIndicator(.visible)
    }

    private var phoneReplayDetents: Set<PresentationDetent> {
        guard self.headerHeight > 0, self.bodyHeight > 0, self.ctaHeight > 0 else {
            return [.large]
        }
        let total = 14 + self.headerHeight + self.bodyHeight + self.ctaHeight + 24 + self.safeAreaBottom
        return [.height(total.rounded(.up))]
    }

    private func padReplayBody(model: GlowGuideModel) -> some View {
        let fallback = self.horizontalSizeClass == .regular
            ? GlowGuideLayout.padMaxWidth
            : GlowGuideLayout.phoneFirstUseMaxWidth
        let width = self.replayWidth ?? fallback
        return self.guideColumn(
            model: model,
            availableWidth: width,
            topPad: 22,
            horizontalPad: 24,
            bottomPad: 20
        )
        .frame(minWidth: 0, idealWidth: GlowGuideLayout.padMaxWidth, maxWidth: GlowGuideLayout.padMaxWidth)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measured in
            if measured > 0 { self.replayWidth = measured }
        }
        .presentationSizing(.fitted)
        .presentationBackground(GlowGuideColors.bg)
        .presentationCornerRadius(18)
        .presentationDragIndicator(.hidden)
    }

    private func guideColumn(
        model: GlowGuideModel,
        availableWidth: CGFloat,
        topPad: CGFloat,
        horizontalPad: CGFloat,
        bottomPad: CGFloat
    ) -> some View {
        let columns = GlowGuideLayout.columnCount(
            isPad: self.isPad,
            width: availableWidth,
            tileCount: model.tiles.count
        )
        return VStack(alignment: .leading, spacing: 0) {
            self.headerRow(model: model)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { self.headerHeight = $0 }

            ViewThatFits(in: .vertical) {
                self.scrollableBody(model: model, columns: columns)
                ScrollView {
                    self.scrollableBody(model: model, columns: columns)
                }
                .scrollBounceBehavior(.basedOnSize)
            }

            self.ctaButton(model: model)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { self.ctaHeight = $0 }
        }
        .padding(.top, topPad)
        .padding(.horizontal, horizontalPad)
        .padding(.bottom, bottomPad)
    }

    private static func lineSpacing(size: CGFloat, weight: UIFont.Weight, multiplier: CGFloat) -> CGFloat {
        max(0, size * multiplier - UIFont.systemFont(ofSize: size, weight: weight).lineHeight)
    }

    private func headerRow(model: GlowGuideModel) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(model.title)
                .font(.system(size: self.titleSize, weight: .bold))
                .tracking(-0.01 * self.titleSize)
                .lineSpacing(Self.lineSpacing(size: self.titleSize, weight: .bold, multiplier: 1.2))
                .foregroundStyle(GlowGuideColors.ink)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 8)

            if !self.reduceMotion {
                Button {
                    self.playback.togglePause(reduceMotion: self.reduceMotion, currentElapsed: self.clock.elapsed)
                    if self.playback.userPaused {
                        self.clock.pause()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(GlowGuideColors.stage)
                            .overlay(Circle().strokeBorder(GlowGuideColors.line2, lineWidth: 1))
                            .frame(width: 28, height: 28)
                        Image(systemName: self.playback.userPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(GlowGuideColors.soft)
                            .offset(x: self.playback.userPaused ? 0.8 : 0)
                            .accessibilityHidden(true)
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, -8)
                .padding(.vertical, -6)
                .accessibilityLabel(self.playback.userPaused ? model.playLabel : model.pauseLabel)
                .accessibilityIdentifier("glow.guide.motionToggle")
            }
        }
        .padding(.bottom, 6)
    }

    private func scrollableBody(model: GlowGuideModel, columns: Int) -> some View {
        let gridColumns = Array(
            repeating: GridItem(.flexible(), spacing: GlowGuideLayout.tileGap, alignment: .top),
            count: columns
        )
        return VStack(alignment: .leading, spacing: 0) {
            Text(model.lead)
                .font(.system(size: self.leadSize, weight: .regular))
                .lineSpacing(Self.lineSpacing(size: self.leadSize, weight: .regular, multiplier: 1.42))
                .foregroundStyle(GlowGuideColors.soft)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 11)

            LazyVGrid(columns: gridColumns, spacing: GlowGuideLayout.tileGap) {
                ForEach(Array(model.tiles.enumerated()), id: \.element.id) { index, tile in
                    self.tileButton(model: model, tile: tile, index: index)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(model.footerLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: self.footerSize, weight: .regular))
                        .lineSpacing(Self.lineSpacing(size: self.footerSize, weight: .regular, multiplier: 1.38))
                        .foregroundStyle(GlowGuideColors.faint)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 10)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { self.bodyHeight = $0 }
    }

    @ViewBuilder
    private func tileButton(model: GlowGuideModel, tile: GlowGuideTile, index: Int) -> some View {
        let isStatic = self.playback.isStatic(for: index, reduceMotion: self.reduceMotion)
        let isActive = !self.reduceMotion && index == self.playback.activeIndex
        let isHighlighted = !self.reduceMotion && (index == self.playback.activeIndex || self.hoveredIndex == index)
        let isFocused = self.focusedTile == index
        let dark = self.colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let stageHeight = GlowGuideLayout.stageHeight(isPad: self.isPad)

        let button = Button {
            self.playback.selectTile(index, tiles: model.tiles, reduceMotion: self.reduceMotion)
            self.clock.reset(to: 0)
        } label: {
            VStack(spacing: 4) {
                Group {
                    if isStatic {
                        Canvas { context, size in
                            GlowGuideArtwork.draw(
                                scene: tile.scene,
                                in: &context,
                                size: size,
                                t: 0,
                                isStatic: true,
                                isPad: tile.isPad,
                                camera: tile.camera,
                                access: model.access,
                                dark: dark
                            )
                        }
                    } else {
                        GlowGuideActiveStage(
                            tile: tile,
                            access: model.access,
                            playing: self.isPlaying,
                            clock: self.clock,
                            dark: dark
                        )
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: stageHeight)
                .accessibilityHidden(true)

                Text(tile.title)
                    .font(.system(size: self.tileTitleSize, weight: .semibold))
                    .lineSpacing(Self.lineSpacing(size: self.tileTitleSize, weight: .semibold, multiplier: 1.2))
                    .foregroundStyle(GlowGuideColors.ink)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Text(tile.caption)
                    .font(.system(size: self.tileCaptionSize, weight: .regular))
                    .lineSpacing(Self.lineSpacing(size: self.tileCaptionSize, weight: .regular, multiplier: 1.28))
                    .foregroundStyle(GlowGuideColors.soft)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .padding(.top, 6)
            .padding(.horizontal, 8)
            .padding(.bottom, 9)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity, alignment: .top)
            .background(GlowGuideColors.stage, in: shape)
            .overlay(shape.strokeBorder(isHighlighted ? GlowGuideColors.accentLine : GlowGuideColors.line, lineWidth: 1.5))
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(GlowGuideColors.accentLine, lineWidth: 2)
                        .padding(-2)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focused(self.$focusedTile, equals: index)
        .onHover { hovering in
            self.hoveredIndex = hovering ? index : (self.hoveredIndex == index ? nil : self.hoveredIndex)
            let previous = self.playback.activeIndex
            self.playback.hoverTile(index, isHovering: hovering, tiles: model.tiles)
            if self.playback.activeIndex != previous {
                self.clock.reset(to: 0)
            }
        }
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("glow.guide.tile.\(tile.scene.identifier)")

        if tile.scene == .modeMobile && !model.access.microphoneDenied {
            let muted = self.playback.isModeMobileMicMuted(tiles: model.tiles, reduceMotion: self.reduceMotion)
            button.accessibilityValue(muted ? model.micMutedLabel : model.micOnLabel)
        } else {
            button
        }
    }

    private func ctaButton(model: GlowGuideModel) -> some View {
        Button(action: self.accept) {
            Text(model.cta)
                .font(.system(size: self.ctaSize, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(GlowGuidePrimaryButtonStyle())
        .keyboardShortcut(.defaultAction)
        .accessibilityIdentifier("glow.guide.cta")
        .padding(.top, 14)
    }
}
