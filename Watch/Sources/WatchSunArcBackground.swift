// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// Dedicated watchOS sun-arc background engineered for Always On Display.
///
/// Screen bounds are measured once outside `TimelineView(.everyMinute)` so the timeline never
/// reads geometry callbacks or view lifecycle state. Daytime glows and the sun mark render as
/// native SwiftUI vector views with zero offscreen `Canvas` transparency layers; nighttime
/// stars and aurora stay visible across `.background` audio sessions while live 60 fps meteors
/// are isolated to an unconditional zero-size `scenePhase` sibling.
struct WatchSunArcBackground: View {
    let palette: SunArcGroundPalette
    let presentationCoordinate: SunArcCoordinate?
    let blackGround: Bool
#if DEBUG
    let debugOverride: SunArcBackgroundDebugOverride?
#endif

    @State private var nightCache = NightSkyCache()

    init(
        palette: SunArcGroundPalette,
        presentationCoordinate: SunArcCoordinate?,
        blackGround: Bool
    ) {
        self.palette = palette
        self.presentationCoordinate = presentationCoordinate
        self.blackGround = blackGround
#if DEBUG
        self.debugOverride = nil
#endif
    }

#if DEBUG
    init(
        palette: SunArcGroundPalette,
        presentationCoordinate: SunArcCoordinate?,
        debugOverride: SunArcBackgroundDebugOverride?,
        blackGround: Bool
    ) {
        self.palette = palette
        self.presentationCoordinate = presentationCoordinate
        self.debugOverride = debugOverride
        self.blackGround = blackGround
    }
#endif

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            TimelineView(.everyMinute) { context in
                let moment = self.resolveMoment(at: context.date)
                let spec = WatchSunArcRenderSpec.resolve(
                    moment: moment,
                    blackGround: self.blackGround,
                    usesDebugScene: self.debugScene != nil
                )
                WatchSunArcFrameView(
                    moment: moment,
                    size: size,
                    blackGround: self.blackGround,
                    usesDebugScene: self.debugScene != nil,
                    spec: spec,
                    nightCache: self.nightCache
                )
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transaction { $0.animation = nil }
    }

    /// A fixed presentation scene for simulator screenshots; always `nil` in release builds.
    private var debugScene: SunArcBackgroundScene? {
#if DEBUG
        self.debugOverride.map {
            SunArcBackgroundScene(
                date: $0.date,
                timeZone: $0.timeZone,
                presentationCoordinate: $0.presentationCoordinate
            )
        }
#else
        nil
#endif
    }

    private func resolveMoment(at timelineDate: Date) -> SunArcBackgroundMoment {
        let date = self.debugScene?.date ?? timelineDate
        let timeZone = self.debugScene?.timeZone ?? .autoupdatingCurrent
        let coordinate = self.debugScene != nil
            ? self.debugScene?.presentationCoordinate
            : self.presentationCoordinate
        return SunArcBackgroundMoment.resolve(
            date: date,
            timeZone: timeZone,
            palette: self.palette,
            appearance: .dark,
            presentationCoordinate: coordinate
        )
    }
}

private struct WatchSunArcFrameView: View {
    let moment: SunArcBackgroundMoment
    let size: CGSize
    let blackGround: Bool
    let usesDebugScene: Bool
    let spec: WatchSunArcRenderSpec
    let nightCache: NightSkyCache

    var body: some View {
        if self.size.width > 0, self.size.height > 0 {
            let (placement, drawing) = self.moment.drawing(
                sceneSize: self.size,
                blackGround: self.blackGround
            )
            let diameter = 2 * placement.tipRadius
            let sunPosition = placement.position(at: min(1, max(0, self.moment.time.t)))
            let nightFrame = NightFrame(
                t: self.moment.time.t,
                night: self.moment.time.night,
                weight: self.moment.twilight.w,
                glows: drawing.glows.map {
                    NightGlow(x: $0.center.x, y: $0.center.y, radius: $0.radius, alpha: $0.alpha)
                }
            )

            ZStack(alignment: .topLeading) {
                Color(sunArcHex: drawing.groundHex)

                ForEach(Array(drawing.glows.enumerated()), id: \.offset) { _, glow in
                    if glow.alpha > 0.002 {
                        let color = Color(sunArcHex: glow.colorHex)
                        Circle()
                            .fill(RadialGradient(
                                gradient: Gradient(stops: [
                                    .init(color: color.opacity(glow.alpha), location: 0),
                                    .init(
                                        color: color.opacity(glow.alpha * SunArc.gradientMidRatio),
                                        location: SunArc.gradientMidStop
                                    ),
                                    .init(color: color.opacity(0), location: 1),
                                ]),
                                center: .center,
                                startRadius: 0,
                                endRadius: glow.radius
                            ))
                            .frame(width: glow.radius * 2, height: glow.radius * 2)
                            .position(glow.center)
                    }
                }

                if self.spec.showsNightSky {
                    NightSkyView(
                        cache: self.nightCache,
                        size: self.size,
                        frame: nightFrame,
                        rise: self.moment.time.riseMinutes,
                        set: self.moment.time.setMinutes,
                        minute: self.spec.nightMinute,
                        dark: true,
                        watch: self.blackGround,
                        visible: true,
                        ownsClock: false
                    )
                }

                WatchNightSkyClock(
                    cache: self.nightCache,
                    size: self.size,
                    frame: nightFrame,
                    rise: self.moment.time.riseMinutes,
                    set: self.moment.time.setMinutes,
                    minute: self.spec.clockMinute,
                    sampledAt: self.moment.sampledAt ?? Date(),
                    blackGround: self.blackGround,
                    usesDebugScene: self.usesDebugScene
                )

                if drawing.drawSun {
                    let transform = SunArcMark.transform(center: sunPosition, diameter: diameter)
                    let ringLineWidth = SunArcMark.scaledRingLineWidth(diameter: diameter)
                    SunArcMark.beamsPath()
                        .applying(transform)
                        .fill(Color(sunArcHex: drawing.beamHex).opacity(drawing.sunOpacity))
                    SunArcMark.ringPath()
                        .applying(transform)
                        .stroke(
                            Color(sunArcHex: drawing.ringHex).opacity(drawing.sunOpacity),
                            style: StrokeStyle(lineWidth: ringLineWidth)
                        )
                }
            }
            .frame(width: self.size.width, height: self.size.height, alignment: .topLeading)
            .clipped()
        } else {
            Color(sunArcHex: self.blackGround ? "#000000" : self.moment.groundHex)
        }
    }
}

/// Sole subscriber to `scenePhase` in the watch background stack. Kept unconditional and zero-size
/// so luminance flips and `.active → .inactive → .background` transitions never rebuild the
/// sun-arc timeline or invalidate `NightSkyView`.
private struct WatchNightSkyClock: View {
    @Environment(\.scenePhase) private var scenePhase
    let cache: NightSkyCache
    let size: CGSize
    let frame: NightFrame
    let rise: Double
    let set: Double
    let minute: Double
    let sampledAt: Date
    let blackGround: Bool
    let usesDebugScene: Bool

    var body: some View {
        let visible = WatchSunArcRenderSpec.liveMeteorsEnabled(
            night: self.frame.night,
            blackGround: self.blackGround,
            usesDebugScene: self.usesDebugScene,
            sceneActive: self.scenePhase == .active
        )
        NightSkyClock(
            cache: self.cache,
            size: self.size,
            frame: self.frame,
            rise: self.rise,
            set: self.set,
            minute: self.minute,
            sampledAt: self.sampledAt,
            visible: visible
        )
    }
}
