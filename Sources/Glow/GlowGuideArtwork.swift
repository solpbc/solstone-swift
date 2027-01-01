// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

nonisolated enum GlowGuideCamera: Equatable, Hashable, Sendable, CaseIterable {
    case front
    case rear
    case both
    case off
}

nonisolated enum GlowGuideScene: String, Equatable, Hashable, Sendable, CaseIterable {
    case openPhone = "open-phone"
    case openIpad = "open-ipad"
    case modeMobile = "mode-mobile"
    case camSwitchDual = "cam-switch-dual"
    case camSwitchSingle = "cam-switch-single"
    case camOpenOff = "cam-open-off"
    case camMove = "cam-move"
    case camPinch = "cam-pinch"
    case closePhone = "close-phone"

    var identifier: String { self.rawValue }

    var viewBox: CGSize {
        switch self {
        case .openIpad: CGSize(width: 240, height: 176)
        default: CGSize(width: 220, height: 176)
        }
    }

    var duration: Double {
        switch self {
        case .openPhone: 3.4
        case .openIpad: 3.5
        case .modeMobile: 5.0
        case .camSwitchDual: 4.4
        case .camSwitchSingle: 3.4
        case .camOpenOff: 3.4
        case .camMove: 3.6
        case .camPinch: 4.5
        case .closePhone: 3.3
        }
    }
}

/// What the system currently refuses, so the drawings never show it working.
nonisolated struct GlowGuideAccess: Equatable, Hashable, Sendable {
    let microphoneDenied: Bool
    let cameraBlocked: Bool
}

/// A day sky means the microphone is taking in. `split` is the resting diagram of both.
nonisolated enum GlowGuideSky: Equatable, Sendable {
    case day
    case night
    case split
}

nonisolated enum GlowGuideTiming {
    static let modeMobileNightStart: Double = 0.23
    static let modeMobileNightEnd: Double = 0.64
    static let modeMobileKeyboardRiseEnd: Double = 0.30
    static let modeMobileKeyboardDropEnd: Double = 0.70

    static func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
        value < low ? low : (value > high ? high : value)
    }

    static func lerp(_ start: Double, _ end: Double, _ t: Double) -> Double {
        start + (end - start) * t
    }

    static func inv(_ t: Double, _ start: Double, _ end: Double) -> Double {
        guard end != start else { return t >= end ? 1 : 0 }
        return self.clamp((t - start) / (end - start), 0, 1)
    }

    static func easeOut(_ x: Double) -> Double {
        1 - pow(1 - self.clamp(x, 0, 1), 3)
    }

    static func easeIn(_ x: Double) -> Double {
        pow(self.clamp(x, 0, 1), 2.4)
    }

    static func easeInOut(_ x: Double) -> Double {
        let t = self.clamp(x, 0, 1)
        return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    static func springOut(_ x: Double) -> Double {
        let t = self.clamp(x, 0, 1)
        if t == 0 || t == 1 { return t }
        let c4 = (2 * Double.pi) / 3.1
        return 1 - pow(2, -9.5 * t) * cos(t * c4 * 1.15)
    }

    static func isModeMobileNight(t: Double) -> Bool {
        t >= self.modeMobileNightStart && t < self.modeMobileNightEnd
    }

    static func sky(scene: GlowGuideScene, t: Double, isStatic: Bool, access: GlowGuideAccess) -> GlowGuideSky {
        if access.microphoneDenied { return .night }
        guard scene == .modeMobile else { return .day }
        if isStatic { return .split }
        return self.isModeMobileNight(t: t) ? .night : .day
    }

    /// The text-free notice that answers a tap on something the system refuses.
    /// It rests in the still frame, and in motion it follows the tap.
    static func showsAccessNotice(scene: GlowGuideScene, t: Double, isStatic: Bool, access: GlowGuideAccess) -> Bool {
        switch scene {
        case .modeMobile: access.microphoneDenied && (isStatic || (t >= 0.60 && t < 0.94))
        case .camOpenOff: access.cameraBlocked && (isStatic || (t >= 0.28 && t < 0.88))
        default: false
        }
    }

    static func camOpenOffShowsOpenCamera(t: Double, isStatic: Bool, access: GlowGuideAccess) -> Bool {
        !access.cameraBlocked && !isStatic && t >= 0.25
            && self.easeInOut(self.inv(t, 0.80, 0.88)) < 0.5
    }

    static func camOpenOffShowsOutline(isStatic: Bool, access: GlowGuideAccess) -> Bool {
        !access.cameraBlocked && isStatic
    }

    /// Keyboard stays hidden (`0`) on the initial day voice beat (`t < 0.23`), rises in night mode,
    /// and drops back to `0` by `t = 0.70` when returning to day.
    static func modeMobileKeyboardProgress(t: Double) -> Double {
        if t < self.modeMobileNightStart { return 0 }
        if t < self.modeMobileNightEnd {
            return self.easeOut(self.inv(t, self.modeMobileNightStart, self.modeMobileKeyboardRiseEnd))
        }
        return 1 - self.easeOut(self.inv(t, self.modeMobileNightEnd, self.modeMobileKeyboardDropEnd))
    }
}

private struct ArtworkPalette {
    let bezel: Color
    let bezelStroke: Color
    let homeBg: Color
    let homeTile: Color
    let homeTile2: Color
    let homeLine: Color
    let dayBg: Color
    let dayWashA: Color
    let dayWashB: Color
    let dayStar: Color
    let dayRipple: Color
    let nightBg: Color
    let nightStar: Color
    let nightText: Color
    let nightRipple: Color
    let edgeGlow: Color
    let kbBg: Color
    let kbKey: Color
    let frontBg: Color
    let frontFg: Color
    let rearBg: Color
    let rearFg: Color
    let rearSun: Color
    let closedBg: Color
    let closedFg: Color
    let pillRim: Color
    let touchFillDay: Color
    let touchStrokeDay: Color
    let touchFillNight: Color
    let touchStrokeNight: Color
    let touchTrail: Color
    let keyBg: Color
    let keyBevel: Color
    let keyStroke: Color
    let keyInk: Color
    let keyHitBg: Color
    let keyHitStroke: Color
    let keyHitInk: Color
    let pipBg: Color
    let pipStroke: Color
    let pipOnBg: Color
    let pipOnStroke: Color
    let pipOnInk: Color
    let pipOffInk: Color
    let ghost: Color

    // For strokes over the night sky, and (`splitTrail`) for ones that cross from it onto a mock.
    static let nightTrail = hex(0xF2A451)
    static let nightGhost = hex(0xFCF3E4, opacity: 0.42)
    static let splitTrail = hex(0xB06A1A)
    static let noticeBg = hex(0x1E1916, opacity: 0.92)
    static let noticeBorder = hex(0x514840)
    static let noticeText = hex(0xFCF3E4)
    static let noticeAction = hex(0xF2A451)

    private static func hex(_ value: UInt32, opacity: Double = 1) -> Color {
        Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: opacity
        )
    }

    static let dayBgLocked = hex(0xFEFCF7)
    static let dayBgClear = hex(0xFEFCF7, opacity: 0)
    static let nightBgLocked = hex(0x02060E)
    static let creamInk = Color.solCream

    static func resolved(dark: Bool) -> Self {
        if dark {
            Self(
                bezel: self.hex(0x17120F),
                bezelStroke: self.hex(0x6E6453),
                homeBg: self.hex(0x2B231C),
                homeTile: self.hex(0x3D3229),
                homeTile2: self.hex(0x352B23),
                homeLine: self.hex(0x514840),
                dayBg: self.dayBgLocked,
                dayWashA: self.hex(0xFFCC33, opacity: 0.34),
                dayWashB: self.hex(0xE8913A, opacity: 0.14),
                dayStar: self.hex(0xD47616),
                dayRipple: self.hex(0xE8913A),
                nightBg: self.nightBgLocked,
                nightStar: self.creamInk,
                nightText: self.creamInk,
                nightRipple: self.hex(0xFCF3E4, opacity: 0.32),
                edgeGlow: self.hex(0xE8913A, opacity: 0.36),
                kbBg: self.hex(0x1F1B18),
                kbKey: self.hex(0x3A332D),
                frontBg: self.hex(0xD8B792),
                frontFg: self.hex(0x4B3A2C),
                rearBg: self.hex(0x6F8273),
                rearFg: self.hex(0x28352C),
                rearSun: self.hex(0xFFDF7D),
                closedBg: self.hex(0x0D0D0D),
                closedFg: self.hex(0x9A9288),
                pillRim: Color(white: 1, opacity: 0.88),
                touchFillDay: self.hex(0xE8913A, opacity: 0.34),
                touchStrokeDay: self.hex(0xA15F17),
                touchFillNight: self.hex(0xFFCC33, opacity: 0.28),
                touchStrokeNight: self.creamInk,
                touchTrail: self.hex(0xB06A1A),
                keyBg: self.hex(0x332820),
                keyBevel: self.hex(0x15100C),
                keyStroke: self.hex(0x5C5147),
                keyInk: self.creamInk,
                keyHitBg: self.hex(0x493524),
                keyHitStroke: self.hex(0xF2A451),
                keyHitInk: self.creamInk,
                pipBg: self.hex(0x2B231C),
                pipStroke: self.hex(0x514840),
                pipOnBg: self.hex(0x493524),
                pipOnStroke: self.hex(0xF2A451),
                pipOnInk: self.hex(0xF2A451),
                pipOffInk: self.hex(0xB0A699),
                ghost: self.hex(0xFCF3E4, opacity: 0.42)
            )
        } else {
            Self(
                bezel: self.hex(0xFEFCF8),
                bezelStroke: self.hex(0x4A4239),
                homeBg: self.hex(0xF4EBD9),
                homeTile: self.hex(0xE5D8BF),
                homeTile2: self.hex(0xECDFC8),
                homeLine: self.hex(0xD3C3A7),
                dayBg: self.dayBgLocked,
                dayWashA: self.hex(0xFFCC33, opacity: 0.34),
                dayWashB: self.hex(0xE8913A, opacity: 0.14),
                dayStar: self.hex(0xD47616),
                dayRipple: self.hex(0xE8913A),
                nightBg: self.nightBgLocked,
                nightStar: self.creamInk,
                nightText: self.creamInk,
                nightRipple: self.hex(0xFCF3E4, opacity: 0.32),
                edgeGlow: self.hex(0xE8913A, opacity: 0.36),
                kbBg: self.hex(0x201D1A),
                kbKey: self.hex(0x3D3731),
                frontBg: self.hex(0xDFC19E),
                frontFg: self.hex(0x4B3A2C),
                rearBg: self.hex(0x7A8E7E),
                rearFg: self.hex(0x28352C),
                rearSun: self.hex(0xFFE285),
                closedBg: self.hex(0x0D0D0D),
                closedFg: self.hex(0x9A9288),
                pillRim: Color(white: 1, opacity: 0.90),
                touchFillDay: self.hex(0xE8913A, opacity: 0.34),
                touchStrokeDay: self.hex(0xA15F17),
                touchFillNight: self.hex(0xFFCC33, opacity: 0.28),
                touchStrokeNight: self.creamInk,
                touchTrail: self.hex(0xA15F17),
                keyBg: self.hex(0xFEFCF8),
                keyBevel: self.hex(0xD5C7AC),
                keyStroke: self.hex(0xCFC0A4),
                keyInk: self.hex(0x1A1A1A),
                keyHitBg: self.hex(0xFBEFDD),
                keyHitStroke: self.hex(0xB06A1A),
                keyHitInk: self.hex(0x1A1A1A),
                pipBg: self.hex(0xFEFCF8),
                pipStroke: self.hex(0xDFD2B8),
                pipOnBg: self.hex(0xFBEFDD),
                pipOnStroke: self.hex(0xB06A1A),
                pipOnInk: self.hex(0xA15F17),
                pipOffInk: self.hex(0x6E6453),
                ghost: self.hex(0x4A4239, opacity: 0.38)
            )
        }
    }
}

private struct ShellFrame {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
    let radius: Double
    let isTablet: Bool

    var cx: Double { self.x + self.w / 2 }
    var rect: CGRect { CGRect(x: self.x, y: self.y, width: self.w, height: self.h) }

    static func phone(cx: Double, cy: Double, w: Double, h: Double) -> Self {
        Self(x: cx - w / 2, y: cy - h / 2, w: w, h: h, radius: 17, isTablet: false)
    }

    static func tablet(cx: Double, cy: Double, w: Double, h: Double) -> Self {
        Self(x: cx - w / 2, y: cy - h / 2, w: w, h: h, radius: 13, isTablet: true)
    }
}

enum GlowGuideArtwork {
    private typealias T = GlowGuideTiming

    static func draw(
        scene: GlowGuideScene,
        in context: inout GraphicsContext,
        size: CGSize,
        t rawT: Double,
        isStatic: Bool,
        isPad: Bool,
        camera: GlowGuideCamera,
        access: GlowGuideAccess,
        dark: Bool
    ) {
        let vb = scene.viewBox
        guard size.width > 0, size.height > 0, vb.width > 0, vb.height > 0 else { return }
        let scale = min(size.width / vb.width, size.height / vb.height)
        let dx = (size.width - vb.width * scale) / 2
        let dy = (size.height - vb.height * scale) / 2
        var ctx = context
        ctx.translateBy(x: dx, y: dy)
        ctx.scaleBy(x: scale, y: scale)

        let t = T.clamp(rawT, 0, 1)
        let palette = ArtworkPalette.resolved(dark: dark)

        switch scene {
        case .openPhone:
            self.drawOpenPhone(&ctx, t: t, isStatic: isStatic, camera: camera, access: access, p: palette)
        case .openIpad:
            self.drawOpenIpad(&ctx, t: t, isStatic: isStatic, camera: camera, access: access, p: palette)
        case .modeMobile:
            self.drawModeMobile(&ctx, t: t, isStatic: isStatic, isPad: isPad, camera: camera, access: access, p: palette)
        case .camSwitchDual:
            self.drawCamSwitchDual(&ctx, t: t, isStatic: isStatic, isPad: isPad, access: access, p: palette)
        case .camSwitchSingle:
            self.drawCamSwitchSingle(&ctx, t: t, isStatic: isStatic, isPad: isPad, access: access, p: palette)
        case .camOpenOff:
            self.drawCamOpenOff(&ctx, t: t, isStatic: isStatic, isPad: isPad, access: access, p: palette)
        case .camMove:
            self.drawCamMove(&ctx, t: t, isStatic: isStatic, isPad: isPad, access: access, p: palette)
        case .camPinch:
            self.drawCamPinch(&ctx, t: t, isStatic: isStatic, isPad: isPad, access: access, p: palette)
        case .closePhone:
            self.drawClosePhone(&ctx, t: t, isStatic: isStatic, isPad: isPad, camera: camera, access: access, p: palette)
        }
    }

    // MARK: - Scenes

    private static func drawOpenPhone(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        camera: GlowGuideCamera,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = ShellFrame.phone(cx: 110, cy: 88, w: 92, h: 148)
        let pillScale = camera == .off ? 0.68 : 0.64
        let pillX = sh.x + sh.w - 17
        let pillY = sh.y + 34
        let startY = sh.y + 26
        let endY = sh.y + 92
        let sky = T.sky(scene: .openPhone, t: t, isStatic: isStatic, access: access)
        let night = sky == .night
        let trail = night ? ArtworkPalette.splitTrail : p.touchTrail

        if isStatic {
            self.drawShell(&ctx, sh, p: p) { screen in
                self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0.45, maxR: 38, p: p)
                self.withOpacity(&screen, 0.9) { layer in
                    self.drawCameraPill(&layer, x: pillX, y: pillY, scaleX: pillScale, scaleY: pillScale, mode: camera, p: p)
                }
                self.withTranslation(&screen, dx: 0, dy: 62) { layer in
                    self.drawHomeMock(&layer, sh: sh, p: p)
                }
            }
            let sy0 = sh.y + 24
            let sy1 = sh.y + 78
            self.drawDashedLine(&ctx, x1: 110, y1: sy0, x2: 110, y2: sy1, color: trail, width: 2, dash: [3, 3])
            self.drawArrowHead(&ctx, x: 110, y: sy1 + 1, angleDeg: 90, color: trail, size: 5)
            self.drawCircle(&ctx, cx: 110, cy: sy0, r: 7, fill: night ? p.touchFillNight : p.touchFillDay, stroke: night ? p.touchStrokeNight : p.touchStrokeDay, strokeWidth: 1.6)
            return
        }

        let press = T.easeOut(T.inv(t, 0.14, 0.22))
        let drag = T.easeInOut(T.inv(t, 0.22, 0.44))
        let commit = T.easeOut(T.inv(t, 0.44, 0.56))
        let lift = T.easeOut(T.inv(t, 0.44, 0.52))
        let reset = T.easeInOut(T.inv(t, 0.80, 0.92))

        let homeY = reset > 0.5 ? 0 : (drag * 54 + commit * (sh.h - 46))
        let homeOp = reset > 0 ? (reset < 0.5 ? 0 : T.inv(reset, 0.5, 1)) : 1
        let dayOp = reset > 0 ? 1 - T.easeOut(T.inv(reset, 0, 0.6)) : 1
        let pillOp = commit * dayOp
        // The home bar sits on the night sky once the home mock has slid past it.
        let barOnNight = night && reset < 0.5 && homeY > sh.h - 8

        self.drawShell(&ctx, sh, p: p, barColor: barOnNight ? ArtworkPalette.creamInk : nil) { screen in
            self.withOpacity(&screen, dayOp) { layer in
                self.drawSky(&layer, sky, rect: sh.rect, ripplePhase: T.inv(t, 0.48, 0.82), maxR: 40, p: p)
            }
            self.withOpacity(&screen, pillOp) { layer in
                self.drawCameraPill(&layer, x: pillX, y: pillY, scaleX: pillScale, scaleY: pillScale, mode: camera, p: p)
            }
            self.withOpacity(&screen, homeOp) { layer in
                self.withTranslation(&layer, dx: 0, dy: homeY) { moved in
                    self.drawHomeMock(&moved, sh: sh, p: p)
                }
            }
        }

        let ty = T.lerp(startY, endY, drag)
        let trailOp = drag * (1 - lift) * 0.65
        if trailOp > 0.001 {
            self.withOpacity(&ctx, trailOp) { layer in
                self.drawDashedLine(&layer, x1: 110, y1: startY, x2: 110, y2: ty, color: trail, width: 2.2, dash: [3, 3.5])
            }
        }
        let touchOp = press * (1 - lift) * (1 - reset)
        self.drawTouchDisc(&ctx, x: 110, y: ty, opacity: touchOp, scale: T.lerp(1.18, 0.88, press), ripplePhase: T.inv(t, 0.14, 0.28), onNight: false, p: p)
    }

    private static func drawOpenIpad(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        camera: GlowGuideCamera,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = ShellFrame.tablet(cx: 120, cy: 80, w: 174, h: 118)
        let colCx = sh.x + sh.w * 0.19
        let pillScale = camera == .off ? 0.66 : 0.62
        let pillX = sh.x + sh.w - 20
        let pillY = sh.y + 28
        let sky = T.sky(scene: .openIpad, t: t, isStatic: isStatic, access: access)
        let night = sky == .night

        if isStatic {
            self.drawShell(&ctx, sh, p: p) { screen in
                self.drawHomeMock(&screen, sh: sh, p: p)
                var clipped = screen
                clipped.clip(to: Path(CGRect(x: sh.x, y: sh.y, width: sh.w * 0.38, height: 54)))
                self.drawSky(&clipped, sky, rect: sh.rect, ripplePhase: 0.45, maxR: 52, p: p)
                self.drawCameraPill(&clipped, x: pillX, y: pillY, scaleX: pillScale, scaleY: pillScale, mode: camera, p: p)
            }
            let trail = night ? ArtworkPalette.splitTrail : p.touchTrail
            self.drawDashedLine(&ctx, x1: colCx, y1: sh.y + 18, x2: colCx, y2: sh.y + 64, color: trail, width: 2, dash: [3, 3], cap: .butt)
            self.drawArrowHead(&ctx, x: colCx, y: sh.y + 65, angleDeg: 90, color: trail, size: 4.5)
            self.drawCircle(&ctx, cx: colCx, cy: sh.y + 18, r: 6.5, fill: night ? p.touchFillNight : p.touchFillDay, stroke: night ? p.touchStrokeNight : p.touchStrokeDay, strokeWidth: 1.5)
            self.withOpacity(&ctx, 0.7) { layer in
                self.drawDashedLine(&layer, x1: sh.x + sh.w * 0.38 + 4, y1: sh.y + 38, x2: sh.x + sh.w * 0.64, y2: sh.y + 38, color: p.touchTrail, width: 1.6, dash: [3, 3], cap: .butt)
            }
            self.drawArrowHead(&ctx, x: sh.x + sh.w * 0.65, y: sh.y + 38, angleDeg: 0, color: p.touchTrail, size: 4)
            self.drawKeycapRow(&ctx, cx: 120, y: 150, labels: ["⌘", "G"], pressed: 0, p: p)
            return
        }

        let press = T.easeOut(T.inv(t, 0.14, 0.22))
        let drag = T.easeInOut(T.inv(t, 0.22, 0.42))
        let expand = T.easeOut(T.inv(t, 0.42, 0.56))
        let lift = T.easeOut(T.inv(t, 0.42, 0.50))
        let reset = T.easeInOut(T.inv(t, 0.80, 0.92))

        let cw = T.lerp(sh.w * 0.38, sh.w, expand)
        let ch = T.lerp(drag * 58, sh.h, expand)
        let glowOp = 1 - reset
        let barOnNight = night && glowOp > 0.5 && ch >= sh.h - 8

        self.drawShell(&ctx, sh, p: p, barColor: barOnNight ? ArtworkPalette.creamInk : nil) { screen in
            self.drawHomeMock(&screen, sh: sh, p: p)
            if glowOp > 0.001, cw > 0.01, ch > 0.01 {
                self.withOpacity(&screen, glowOp) { layer in
                    layer.clip(to: Path(CGRect(x: sh.x, y: sh.y, width: cw, height: ch)))
                    self.drawSky(&layer, sky, rect: sh.rect, ripplePhase: T.inv(t, 0.48, 0.82), maxR: 54, p: p)
                    self.withOpacity(&layer, expand) { pillLayer in
                        self.drawCameraPill(&pillLayer, x: pillX, y: pillY, scaleX: pillScale, scaleY: pillScale, mode: camera, p: p)
                    }
                }
            }
        }

        let ty = T.lerp(sh.y + 20, sh.y + 72, drag)
        let trailOp = drag * (1 - lift) * 0.6
        // The finger is over the mock until the sky has grown under it.
        let fingerOnNight = night && ch > ty - sh.y
        if trailOp > 0.001 {
            self.withOpacity(&ctx, trailOp) { layer in
                self.drawDashedLine(&layer, x1: colCx, y1: sh.y + 20, x2: colCx, y2: ty, color: night && expand > 0 ? ArtworkPalette.splitTrail : p.touchTrail, width: 2, dash: [3, 3])
            }
        }
        self.drawTouchDisc(&ctx, x: colCx, y: ty, opacity: press * (1 - lift) * (1 - reset), scale: T.lerp(1.16, 0.88, press), ripplePhase: T.inv(t, 0.14, 0.26), onNight: fingerOnNight, p: p)
        self.drawKeycapRow(&ctx, cx: 120, y: 150, labels: ["⌘", "G"], pressed: 0, p: p)
    }

    private static func drawModeMobile(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        isPad: Bool,
        camera: GlowGuideCamera,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = isPad
            ? ShellFrame.tablet(cx: 110, cy: 76, w: 152, h: 106)
            : ShellFrame.phone(cx: 110, cy: 76, w: 86, h: 134)
        let bandW = isPad ? 18.0 : 13.0
        let kbH = isPad ? 36.0 : 42.0
        let micY = isPad ? 150.0 : 159.0

        if access.microphoneDenied {
            self.drawModeMobileMicrophoneOff(&ctx, t: t, isStatic: isStatic, sh: sh, isPad: isPad, camera: camera, access: access, p: p)
            return
        }

        let sky = T.sky(scene: .modeMobile, t: t, isStatic: isStatic, access: access)

        if isStatic {
            self.drawShell(&ctx, sh, p: p, barColor: p.bezelStroke) { screen in
                self.drawSky(&screen, .day, rect: sh.rect, ripplePhase: 0.45, maxR: 32, p: p)
                var rightHalf = screen
                rightHalf.clip(to: Path(CGRect(x: 110, y: sh.y, width: sh.w / 2, height: sh.h)))
                self.drawNightSky(&rightHalf, rect: sh.rect, p: p)
                self.withOpacity(&rightHalf, 0.75) { layer in
                    layer.fill(Path(CGRect(x: sh.x + sh.w - bandW, y: sh.y, width: bandW, height: sh.h)), with: .color(p.edgeGlow))
                }
                self.withOpacity(&rightHalf, 0.85) { layer in
                    self.fillRoundedRect(&layer, x: 114, y: sh.y + sh.h * 0.31, w: 20, h: 3, r: 1.5, color: p.nightText)
                }
                self.withOpacity(&rightHalf, 0.70) { layer in
                    self.fillRoundedRect(&layer, x: 114, y: sh.y + sh.h * 0.38, w: 14, h: 3, r: 1.5, color: p.nightText)
                }
                self.drawKeyboard(&rightHalf, x: sh.x, y: sh.y + sh.h - kbH, w: sh.w, h: kbH, p: p)
                self.drawDashedLine(&screen, x1: 110, y1: sh.y, x2: 110, y2: sh.y + sh.h, color: p.touchTrail, width: 1.2, dash: [2, 2], cap: .butt)
            }
            self.drawMicPip(&ctx, cx: 110, cy: micY, muted: false, p: p)
            self.drawTouchDisc(&ctx, x: sh.x + sh.w - bandW / 2, y: sh.y + sh.h * 0.40, opacity: 0.9, scale: 0.95, ripplePhase: 0, onNight: true, p: p)
            return
        }

        let isNight = sky == .night
        let kbUp = T.modeMobileKeyboardProgress(t: t)
        let pillScale = camera == .off ? 0.56 : 0.52

        self.drawShell(&ctx, sh, p: p, barColor: isNight ? ArtworkPalette.creamInk : p.bezelStroke) { screen in
            if !isNight {
                let ph = t < T.modeMobileNightStart ? T.inv(t, 0, T.modeMobileNightStart) : T.inv(t, 0.66, 0.96)
                self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: ph, maxR: isPad ? 46 : 36, p: p)
            } else {
                self.drawNightSky(&screen, rect: sh.rect, p: p)
                let type1 = T.easeOut(T.inv(t, 0.29, 0.40))
                let type2 = T.easeOut(T.inv(t, 0.41, 0.50))
                let max1 = isPad ? 56.0 : 38.0
                let max2 = isPad ? 38.0 : 26.0
                let w1 = type1 * max1
                let w2 = type2 * max2
                let onLine2 = type2 > 0.02
                let caretX = onLine2 ? 110 + w2 / 2 + 2 : 110 + w1 / 2 + 2
                let caretY = onLine2 ? sh.y + sh.h * 0.345 : sh.y + sh.h * 0.275

                let rph = T.inv(t, 0.32, 0.52)
                let nRipOp = sin(rph * Double.pi) * 0.45
                if nRipOp > 0.001 {
                    self.withOpacity(&screen, nRipOp) { layer in
                        self.drawCircle(&layer, cx: caretX, cy: caretY + 3, r: 3 + T.easeOut(rph) * 26, fill: nil, stroke: p.nightRipple, strokeWidth: 1.2)
                    }
                }
                if w1 > 0.1 {
                    self.withOpacity(&screen, 0.88) { layer in
                        self.fillRoundedRect(&layer, x: 110 - w1 / 2, y: sh.y + sh.h * 0.29, w: w1, h: 3.4, r: 1.7, color: p.nightText)
                    }
                }
                if w2 > 0.1 {
                    self.withOpacity(&screen, 0.72) { layer in
                        self.fillRoundedRect(&layer, x: 110 - w2 / 2, y: sh.y + sh.h * 0.36, w: w2, h: 3.4, r: 1.7, color: p.nightText)
                    }
                }
                let caretOp = sin(t * 48) > -0.25 ? 0.95 : 0.20
                self.withOpacity(&screen, caretOp) { layer in
                    self.fillRoundedRect(&layer, x: caretX, y: caretY, w: 1.4, h: 7.5, r: 0.7, color: p.nightText)
                }

                let edgeCue = T.easeOut(T.inv(t, 0.54, 0.60)) * 0.75
                if edgeCue > 0.001 {
                    self.withOpacity(&screen, edgeCue) { layer in
                        layer.fill(Path(CGRect(x: sh.x, y: sh.y, width: bandW, height: sh.h)), with: .color(p.edgeGlow))
                        layer.fill(Path(CGRect(x: sh.x + sh.w - bandW, y: sh.y, width: bandW, height: sh.h)), with: .color(p.edgeGlow))
                    }
                }
            }

            if kbUp > 0.001 {
                self.drawKeyboard(&screen, x: sh.x, y: sh.y + sh.h - kbUp * kbH, w: sh.w, h: kbH, p: p)
            }
            self.drawCameraPill(&screen, x: sh.x + sh.w - 15, y: sh.y + 24, scaleX: pillScale, scaleY: pillScale, mode: camera, p: p)
        }

        // External microphone pip sits outside the device frame.
        self.drawMicPip(&ctx, cx: 110, cy: micY, muted: isNight, p: p)

        let tap1 = T.inv(t, 0.16, 0.27)
        let tap2 = T.inv(t, 0.57, 0.68)
        if tap1 > 0 && tap1 < 1 {
            let op = sin(tap1 * Double.pi)
            self.drawTouchDisc(&ctx, x: 110, y: sh.y + sh.h * 0.46, opacity: op, scale: T.lerp(1.15, 0.84, op), ripplePhase: T.inv(t, 0.20, 0.27), onNight: t >= T.modeMobileNightStart, p: p)
        } else if tap2 > 0 && tap2 < 1 {
            let op = sin(tap2 * Double.pi)
            self.drawTouchDisc(&ctx, x: sh.x + bandW / 2, y: sh.y + sh.h * 0.46, opacity: op, scale: T.lerp(1.15, 0.84, op), ripplePhase: T.inv(t, 0.61, 0.68), onNight: t < T.modeMobileNightEnd, p: p)
        }
    }

    /// With the microphone refused a glow is in typing mode from the start, and a tap at the edge stays there.
    private static func drawModeMobileMicrophoneOff(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        sh: ShellFrame,
        isPad: Bool,
        camera: GlowGuideCamera,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let bandW = isPad ? 18.0 : 13.0
        let kbH = isPad ? 36.0 : 42.0
        let micY = isPad ? 150.0 : 159.0
        let sky = T.sky(scene: .modeMobile, t: t, isStatic: isStatic, access: access)
        let showsNotice = T.showsAccessNotice(scene: .modeMobile, t: t, isStatic: isStatic, access: access)
        let reset = isStatic ? 0 : T.easeOut(T.inv(t, 0.92, 1))
        let type1 = isStatic ? 1 : T.easeOut(T.inv(t, 0.10, 0.24)) * (1 - reset)
        let type2 = isStatic ? 1 : T.easeOut(T.inv(t, 0.26, 0.38)) * (1 - reset)
        let w1 = type1 * (isPad ? 56.0 : 38.0)
        let w2 = type2 * (isPad ? 38.0 : 26.0)

        self.drawShell(&ctx, sh, p: p, barColor: ArtworkPalette.creamInk) { screen in
            self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
            if isStatic {
                self.withOpacity(&screen, 0.75) { layer in
                    layer.fill(Path(CGRect(x: sh.x + sh.w - bandW, y: sh.y, width: bandW, height: sh.h)), with: .color(p.edgeGlow))
                }
            } else {
                let edgeCue = T.easeOut(T.inv(t, 0.46, 0.54)) * (1 - T.easeOut(T.inv(t, 0.64, 0.72))) * 0.75
                self.withOpacity(&screen, edgeCue) { layer in
                    layer.fill(Path(CGRect(x: sh.x, y: sh.y, width: bandW, height: sh.h)), with: .color(p.edgeGlow))
                    layer.fill(Path(CGRect(x: sh.x + sh.w - bandW, y: sh.y, width: bandW, height: sh.h)), with: .color(p.edgeGlow))
                }
                let ripple = T.inv(t, 0.16, 0.36)
                self.withOpacity(&screen, sin(ripple * Double.pi) * 0.45) { layer in
                    let onLine2 = type2 > 0.02
                    self.drawCircle(&layer, cx: 110 + (onLine2 ? w2 : w1) / 2 + 2, cy: sh.y + sh.h * (onLine2 ? 0.345 : 0.275) + 3, r: 3 + T.easeOut(ripple) * 24, fill: nil, stroke: p.nightRipple, strokeWidth: 1.2)
                }
            }
            if w1 > 0.1 {
                self.withOpacity(&screen, 0.88) { layer in
                    self.fillRoundedRect(&layer, x: 110 - w1 / 2, y: sh.y + sh.h * 0.29, w: w1, h: 3.4, r: 1.7, color: p.nightText)
                }
            }
            if w2 > 0.1 {
                self.withOpacity(&screen, 0.72) { layer in
                    self.fillRoundedRect(&layer, x: 110 - w2 / 2, y: sh.y + sh.h * 0.36, w: w2, h: 3.4, r: 1.7, color: p.nightText)
                }
            }
            if !isStatic {
                let onLine2 = type2 > 0.02
                let caretOp = (sin(t * 48) > -0.25 ? 0.95 : 0.20) * (1 - reset)
                self.withOpacity(&screen, caretOp) { layer in
                    self.fillRoundedRect(&layer, x: 110 + (onLine2 ? w2 : w1) / 2 + 2, y: sh.y + sh.h * (onLine2 ? 0.345 : 0.275), w: 1.4, h: 7.5, r: 0.7, color: p.nightText)
                }
            }
            self.drawKeyboard(&screen, x: sh.x, y: sh.y + sh.h - kbH, w: sh.w, h: kbH, p: p)
            if !isStatic {
                let pillScale = camera == .off ? 0.56 : 0.52
                self.drawCameraPill(&screen, x: sh.x + sh.w - 15, y: sh.y + 24, scaleX: pillScale, scaleY: pillScale, mode: camera, p: p)
            }
            if showsNotice {
                let opacity = isStatic ? 1 : T.easeOut(T.inv(t, 0.60, 0.68)) * (1 - T.easeOut(T.inv(t, 0.86, 0.94)))
                self.drawAccessNotice(&screen, x: sh.x + 6, y: sh.y + 16, w: 52, h: 13, opacity: opacity)
            }
        }

        self.drawMicPip(&ctx, cx: 110, cy: micY, muted: true, p: p)

        if isStatic {
            self.drawTouchDisc(&ctx, x: sh.x + sh.w - bandW / 2, y: sh.y + sh.h * 0.52, opacity: 0.9, scale: 0.95, ripplePhase: 0, onNight: true, p: p)
            return
        }
        let tap = T.inv(t, 0.52, 0.64)
        if tap > 0 && tap < 1 {
            let op = sin(tap * Double.pi)
            self.drawTouchDisc(&ctx, x: sh.x + bandW / 2, y: sh.y + sh.h * 0.50, opacity: op, scale: T.lerp(1.15, 0.84, op), ripplePhase: T.inv(t, 0.56, 0.64), onNight: true, p: p)
        }
    }

    private static func drawCamSwitchDual(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        isPad: Bool,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = self.cameraShell(isPad: isPad)
        let px = 110.0
        let py = 86.0
        let baseScale = 1.55
        let sky = T.sky(scene: .camSwitchDual, t: t, isStatic: isStatic, access: access)
        let barColor: Color? = sky == .night ? ArtworkPalette.creamInk : nil

        if isStatic {
            self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
                self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
                self.drawCameraPill(&screen, x: px, y: py, scaleX: baseScale, scaleY: baseScale, mode: .both, frontOnTop: true, p: p)
            }
            self.drawTouchDisc(&ctx, x: px, y: py + 15, opacity: 0.9, scale: 0.96, ripplePhase: 0.3, onNight: false, p: p)
            return
        }

        let tap1 = T.inv(t, 0.14, 0.24)
        let tap2 = T.inv(t, 0.48, 0.58)
        let pop1 = sin(T.inv(t, 0.19, 0.27) * Double.pi) * 0.08
        let pop2 = sin(T.inv(t, 0.53, 0.61) * Double.pi) * 0.08
        let sc = baseScale + pop1 + pop2
        let mode: GlowGuideCamera = (t < 0.20 || t >= 0.90) ? .front : (t < 0.54 ? .both : .rear)
        let bottomFlash = sin(T.inv(t, 0.49, 0.55) * Double.pi) * 0.85

        self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
            self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
            self.drawCameraPill(&screen, x: px, y: py, scaleX: sc, scaleY: sc, mode: mode, frontOnTop: true, bottomFlash: bottomFlash, p: p)
        }

        if tap1 > 0 && tap1 < 1 {
            let op = sin(tap1 * Double.pi)
            self.drawTouchDisc(&ctx, x: px, y: py, opacity: op, scale: T.lerp(1.15, 0.86, op), ripplePhase: T.inv(t, 0.17, 0.24), onNight: false, p: p)
        } else if tap2 > 0 && tap2 < 1 {
            let op = sin(tap2 * Double.pi)
            self.drawTouchDisc(&ctx, x: px, y: py + 15, opacity: op, scale: T.lerp(1.15, 0.86, op), ripplePhase: T.inv(t, 0.51, 0.58), onNight: false, p: p)
        }
    }

    private static func drawCamSwitchSingle(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        isPad: Bool,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = self.cameraShell(isPad: isPad)
        let px = 110.0
        let py = 86.0
        let baseScale = 1.55
        let sky = T.sky(scene: .camSwitchSingle, t: t, isStatic: isStatic, access: access)
        let barColor: Color? = sky == .night ? ArtworkPalette.creamInk : nil
        let trail = sky == .night ? ArtworkPalette.nightTrail : p.touchTrail

        if isStatic {
            self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
                self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
                self.drawCameraPill(&screen, x: px, y: py, scaleX: baseScale, scaleY: baseScale, mode: .rear, p: p)
            }
            self.withOpacity(&ctx, 0.9) { layer in
                // Elliptical arc matching M(px-24, py-34) A26 16 0 0 1 (px+24, py-34).
                let cy = (py - 34) + 16.0 * (5.0 / 13.0)
                let start = atan2(-5.0, -12.0)
                let end = atan2(-5.0, 12.0)
                var arc = Path()
                let transform = CGAffineTransform(translationX: px, y: cy).scaledBy(x: 26, y: 16)
                arc.addRelativeArc(center: .zero, radius: 1, startAngle: .radians(start), delta: .radians(end - start), transform: transform)
                layer.stroke(arc, with: .color(trail), style: StrokeStyle(lineWidth: 1.7, dash: [3, 2.5]))
                self.drawArrowHead(&layer, x: px + 25, y: py - 33, angleDeg: 36, color: trail, size: 4)
            }
            self.drawTouchDisc(&ctx, x: px, y: py, opacity: 0.9, scale: 0.96, ripplePhase: 0, onNight: false, p: p)
            return
        }

        let tap = T.inv(t, 0.18, 0.30)
        let flip = T.inv(t, 0.24, 0.34)
        let sx = (flip > 0 && flip < 1) ? max(0.15, abs(cos(flip * Double.pi))) : 1
        let mode: GlowGuideCamera = (t >= 0.29 && t < 0.84) ? .rear : .front

        self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
            self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
            self.drawCameraPill(&screen, x: px, y: py, scaleX: baseScale * sx, scaleY: baseScale, mode: mode, p: p)
        }
        if tap > 0 && tap < 1 {
            let op = sin(tap * Double.pi)
            self.drawTouchDisc(&ctx, x: px, y: py, opacity: op, scale: T.lerp(1.15, 0.86, op), ripplePhase: T.inv(t, 0.22, 0.30), onNight: false, p: p)
        }
    }

    private static func drawCamOpenOff(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        isPad: Bool,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = self.cameraShell(isPad: isPad)
        let px = 110.0
        // A refused camera makes room above the closed capsule for the notice.
        let py = access.cameraBlocked ? 94.0 : 86.0
        let sky = T.sky(scene: .camOpenOff, t: t, isStatic: isStatic, access: access)
        let night = sky == .night
        let barColor: Color? = night ? ArtworkPalette.creamInk : nil
        let showsNotice = T.showsAccessNotice(scene: .camOpenOff, t: t, isStatic: isStatic, access: access)

        if isStatic {
            self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
                self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
                self.drawCameraPill(&screen, x: px, y: py, scaleX: 1.45, scaleY: 1.45, mode: .off, p: p)
                if showsNotice {
                    self.drawAccessNotice(&screen, x: sh.x + 9, y: sh.y + 17, w: sh.w - 18, h: 15, opacity: 1)
                }
            }
            if T.camOpenOffShowsOutline(isStatic: isStatic, access: access) {
                let outline = Path(roundedRect: CGRect(x: px - 22, y: py - 32, width: 44, height: 64), cornerRadius: 22)
                ctx.stroke(outline, with: .color(night ? ArtworkPalette.nightGhost : p.ghost), style: StrokeStyle(lineWidth: 1.4, dash: [3, 3]))
            }
            self.drawTouchDisc(&ctx, x: px, y: py, opacity: 0.9, scale: 0.95, ripplePhase: 0.3, onNight: night, p: p)
            return
        }

        let tap = T.inv(t, 0.18, 0.30)
        let open = T.springOut(T.inv(t, 0.25, 0.42))
        let isOpen = T.camOpenOffShowsOpenCamera(t: t, isStatic: isStatic, access: access)
        let closedScale = access.cameraBlocked ? 1.42 - sin(T.inv(t, 0.22, 0.34) * Double.pi) * 0.10 : 1.38
        let sc = isOpen ? T.lerp(0.9, 1.52, open) : closedScale

        self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
            self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
            self.drawCameraPill(&screen, x: px, y: py, scaleX: sc, scaleY: sc, mode: isOpen ? .front : .off, p: p)
            if showsNotice {
                let opacity = T.easeOut(T.inv(t, 0.28, 0.38)) * (1 - T.easeOut(T.inv(t, 0.78, 0.88)))
                self.drawAccessNotice(&screen, x: sh.x + 9, y: sh.y + 17, w: sh.w - 18, h: 15, opacity: opacity)
            }
        }
        if tap > 0 && tap < 1 {
            let op = sin(tap * Double.pi)
            self.drawTouchDisc(&ctx, x: px, y: py, opacity: op, scale: T.lerp(1.15, 0.86, op), ripplePhase: T.inv(t, 0.22, 0.30), onNight: night, p: p)
        }
    }

    private static func drawCamMove(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        isPad: Bool,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = self.cameraShell(isPad: isPad)
        let sky = T.sky(scene: .camMove, t: t, isStatic: isStatic, access: access)
        let barColor: Color? = sky == .night ? ArtworkPalette.creamInk : nil
        let trail = sky == .night ? ArtworkPalette.nightTrail : p.touchTrail
        let ghost = sky == .night ? ArtworkPalette.nightGhost : p.ghost
        let x0 = isPad ? sh.x + sh.w - 30 : sh.x + sh.w - 22
        let y0 = isPad ? sh.y + 30 : sh.y + 38
        let x1 = isPad ? sh.x + 32 : sh.x + 24
        let y1 = isPad ? sh.y + sh.h - 30 : sh.y + sh.h - 38
        let cpx = (x0 + x1) / 2 - 10
        let cpy = (y0 + y1) / 2 - 8

        let ghostRect = CGRect(x: x0 - 11, y: y0 - 16, width: 22, height: 32)
        var curve = Path()
        curve.move(to: CGPoint(x: x0, y: y0))
        curve.addQuadCurve(to: CGPoint(x: x1, y: y1), control: CGPoint(x: cpx, y: cpy))

        if isStatic {
            self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
                self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
                self.withOpacity(&screen, 0.85) { layer in
                    layer.stroke(Path(roundedRect: ghostRect, cornerRadius: 11), with: .color(ghost), style: StrokeStyle(lineWidth: 1.2, dash: [2.5, 2.5]))
                }
                self.withOpacity(&screen, 0.75) { layer in
                    layer.stroke(curve, with: .color(trail), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [3, 3]))
                }
                self.withOpacity(&screen, 0.85) { layer in
                    self.drawArrowHead(&layer, x: x1 + 9, y: y1 - 7, angleDeg: 138, color: trail, size: 4.2)
                }
                self.drawCameraPill(&screen, x: x1, y: y1, scaleX: 0.82, scaleY: 0.82, mode: .front, p: p)
            }
            self.drawTouchDisc(&ctx, x: x1, y: y1, opacity: 0.9, scale: 0.92, ripplePhase: 0, onNight: false, p: p)
            return
        }

        let press = T.easeOut(T.inv(t, 0.14, 0.22))
        let drag = T.easeInOut(T.inv(t, 0.22, 0.56))
        let drop = T.easeOut(T.inv(t, 0.56, 0.64))
        let reset = T.easeInOut(T.inv(t, 0.82, 0.92))

        let u = reset > 0.5 ? 0 : drag
        let m = 1 - u
        let px = m * m * x0 + 2 * m * u * cpx + u * u * x1
        let py = m * m * y0 + 2 * m * u * cpy + u * u * y1
        let hold = press * (1 - drop)
        let sc = 0.82 + hold * 0.08
        let pillOp = reset > 0 ? abs(cos(reset * Double.pi)) : 1

        self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
            self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
            self.withOpacity(&screen, drag * (1 - drop) * 0.65) { layer in
                layer.stroke(Path(roundedRect: ghostRect, cornerRadius: 11), with: .color(ghost), style: StrokeStyle(lineWidth: 1.2, dash: [2.5, 2.5]))
            }
            self.withOpacity(&screen, drag * (1 - drop) * 0.60) { layer in
                layer.stroke(curve, with: .color(trail), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [3, 3]))
            }
            self.withOpacity(&screen, pillOp) { layer in
                self.drawCameraPill(&layer, x: px, y: py, scaleX: sc, scaleY: sc, mode: .front, shadowOpacity: hold * 0.8, p: p)
            }
        }
        self.drawTouchDisc(&ctx, x: px, y: py, opacity: hold * (1 - reset), scale: T.lerp(1.14, 0.88, press), ripplePhase: T.inv(t, 0.14, 0.24), onNight: false, p: p)
    }

    private static func drawCamPinch(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        isPad: Bool,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = self.cameraShell(isPad: isPad)
        let px = 110.0
        let py = 86.0
        let ghostRect = CGRect(x: px - 24, y: py - 35, width: 48, height: 70)
        let sky = T.sky(scene: .camPinch, t: t, isStatic: isStatic, access: access)
        let night = sky == .night
        let barColor: Color? = night ? ArtworkPalette.creamInk : nil
        let trail = night ? ArtworkPalette.nightTrail : p.touchTrail
        let ghost = night ? ArtworkPalette.nightGhost : p.ghost

        if isStatic {
            self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
                self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
                self.withOpacity(&screen, 0.9) { layer in
                    layer.stroke(Path(roundedRect: ghostRect, cornerRadius: 24), with: .color(ghost), style: StrokeStyle(lineWidth: 1.3, dash: [3, 3]))
                }
                self.drawCameraPill(&screen, x: px, y: py, scaleX: 1.25, scaleY: 1.25, mode: .off, p: p)
            }
            self.drawLine(&ctx, x1: px - 36, y1: py - 34, x2: px - 14, y2: py - 14, color: trail, width: 1.8)
            self.drawArrowHead(&ctx, x: px - 13, y: py - 13, angleDeg: 42, color: trail, size: 4)
            self.drawLine(&ctx, x1: px + 36, y1: py + 34, x2: px + 14, y2: py + 14, color: trail, width: 1.8)
            self.drawArrowHead(&ctx, x: px + 13, y: py + 13, angleDeg: -138, color: trail, size: 4)
            return
        }

        let appear = T.easeOut(T.inv(t, 0.08, 0.14))
        let pinch = T.easeInOut(T.inv(t, 0.14, 0.38))
        let snap = t >= 0.38 && t < 0.67
        let lift = T.easeOut(T.inv(t, 0.38, 0.44))
        let reopenTap = T.inv(t, 0.62, 0.72)
        let reopenSpring = T.springOut(T.inv(t, 0.67, 0.80))

        let mode: GlowGuideCamera
        let sc: Double
        if snap {
            mode = .off
            sc = T.lerp(0.92, 1.24, T.springOut(T.inv(t, 0.38, 0.46)))
        } else if t >= 0.67 {
            mode = .front
            sc = T.lerp(0.85, 1.68, reopenSpring)
        } else {
            mode = .front
            sc = T.lerp(1.68, 0.92, pinch)
        }
        let ghostOp = pinch * (1 - reopenSpring) * (t >= 0.88 ? 0 : 0.75)

        self.drawShell(&ctx, sh, p: p, barColor: barColor) { screen in
            self.drawSky(&screen, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
            self.withOpacity(&screen, ghostOp) { layer in
                layer.stroke(Path(roundedRect: ghostRect, cornerRadius: 24), with: .color(ghost), style: StrokeStyle(lineWidth: 1.3, dash: [3, 3]))
            }
            self.drawCameraPill(&screen, x: px, y: py, scaleX: sc, scaleY: sc, mode: mode, p: p)
        }

        let spread = T.lerp(34, 10, pinch)
        let dop = appear * (1 - lift)
        self.drawTouchDisc(&ctx, x: px - spread * 0.78, y: py - spread, opacity: dop, scale: 0.86, ripplePhase: 0, onNight: night, p: p)
        self.drawTouchDisc(&ctx, x: px + spread * 0.78, y: py + spread, opacity: dop, scale: 0.86, ripplePhase: 0, onNight: night, p: p)

        if reopenTap > 0 && reopenTap < 1 {
            let op = sin(reopenTap * Double.pi)
            self.drawTouchDisc(&ctx, x: px, y: py, opacity: op, scale: T.lerp(1.12, 0.86, op), ripplePhase: T.inv(t, 0.65, 0.72), onNight: night, p: p)
        }
    }

    private static func drawClosePhone(
        _ ctx: inout GraphicsContext,
        t: Double,
        isStatic: Bool,
        isPad: Bool,
        camera: GlowGuideCamera,
        access: GlowGuideAccess,
        p: ArtworkPalette
    ) {
        let sh = isPad
            ? ShellFrame.tablet(cx: 110, cy: 78, w: 152, h: 106)
            : ShellFrame.phone(cx: 110, cy: 88, w: 92, h: 148)
        let pillScale = camera == .off ? 0.66 : 0.60
        let pillX = sh.x + sh.w - 17
        let pillY = sh.y + 30
        let startY = sh.y + sh.h - 24
        let endY = sh.y + (isPad ? 28 : 42)
        let sky = T.sky(scene: .closePhone, t: t, isStatic: isStatic, access: access)
        let night = sky == .night

        if isStatic {
            self.drawShell(&ctx, sh, p: p) { screen in
                self.drawHomeMock(&screen, sh: sh, p: p)
                self.withTranslation(&screen, dx: 0, dy: -sh.h * 0.45) { layer in
                    self.drawSky(&layer, sky, rect: sh.rect, ripplePhase: 0, maxR: 0, p: p)
                    self.drawCameraPill(&layer, x: pillX, y: pillY, scaleX: pillScale, scaleY: pillScale, mode: camera, p: p)
                }
            }
            let trail = night ? ArtworkPalette.splitTrail : p.touchTrail
            self.drawDashedLine(&ctx, x1: 110, y1: startY, x2: 110, y2: endY, color: trail, width: 2, dash: [3, 3], cap: .butt)
            self.drawArrowHead(&ctx, x: 110, y: endY - 1, angleDeg: -90, color: trail, size: 5)
            self.drawCircle(&ctx, cx: 110, cy: startY, r: 7, fill: p.touchFillDay, stroke: p.touchStrokeDay, strokeWidth: 1.6)
            if isPad {
                self.drawKeycapRow(&ctx, cx: 110, y: 150, labels: ["esc", "⌘W"], pressed: 0, p: p)
            }
            return
        }

        let press = T.easeOut(T.inv(t, 0.16, 0.24))
        let drag = T.easeInOut(T.inv(t, 0.24, 0.46))
        let dismiss = T.easeIn(T.inv(t, 0.44, 0.56))
        let lift = T.easeOut(T.inv(t, 0.44, 0.52))
        let reset = T.easeInOut(T.inv(t, 0.80, 0.92))

        let gy = reset > 0.5 ? 0 : -(drag * (sh.h * 0.45) + dismiss * (sh.h * 0.65))
        let glowOp = reset > 0 ? (reset < 0.5 ? 0 : T.inv(reset, 0.5, 1)) : 1

        // The finger and the home bar are on the glow until it slides away.
        let barOnNight = night && glowOp > 0.5 && gy > -8

        self.drawShell(&ctx, sh, p: p, barColor: barOnNight ? ArtworkPalette.creamInk : nil) { screen in
            self.drawHomeMock(&screen, sh: sh, p: p)
            self.withOpacity(&screen, glowOp) { layer in
                self.withTranslation(&layer, dx: 0, dy: gy) { moved in
                    self.drawSky(&moved, sky, rect: sh.rect, ripplePhase: T.inv(t, 0, 0.30), maxR: 34, p: p)
                    self.drawCameraPill(&moved, x: pillX, y: pillY, scaleX: pillScale, scaleY: pillScale, mode: camera, p: p)
                }
            }
        }

        let ty = T.lerp(startY, endY, drag)
        let trailOp = drag * (1 - lift) * 0.62
        if trailOp > 0.001 {
            self.withOpacity(&ctx, trailOp) { layer in
                self.drawDashedLine(&layer, x1: 110, y1: startY, x2: 110, y2: ty, color: night ? ArtworkPalette.nightTrail : p.touchTrail, width: 2.2, dash: [3, 3.5])
            }
        }
        self.drawTouchDisc(&ctx, x: 110, y: ty, opacity: press * (1 - lift) * (1 - reset), scale: T.lerp(1.16, 0.88, press), ripplePhase: T.inv(t, 0.16, 0.26), onNight: night, p: p)
        if isPad {
            self.drawKeycapRow(&ctx, cx: 110, y: 150, labels: ["esc", "⌘W"], pressed: 0, p: p)
        }
    }

    // MARK: - Primitives

    private static func cameraShell(isPad: Bool) -> ShellFrame {
        isPad
            ? ShellFrame.tablet(cx: 110, cy: 88, w: 156, h: 114)
            : ShellFrame.phone(cx: 110, cy: 88, w: 92, h: 148)
    }

    private static func drawShell(
        _ ctx: inout GraphicsContext,
        _ sh: ShellFrame,
        p: ArtworkPalette,
        barColor: Color? = nil,
        screenContent: (inout GraphicsContext) -> Void
    ) {
        let pad = sh.isTablet ? 3.0 : 2.5
        let outerR = sh.isTablet ? sh.radius + 2.5 : sh.radius + 2.0
        let outer = Path(roundedRect: CGRect(x: sh.x - pad, y: sh.y - pad, width: sh.w + pad * 2, height: sh.h + pad * 2), cornerRadius: outerR)
        ctx.fill(outer, with: .color(p.bezel))
        ctx.stroke(outer, with: .color(p.bezelStroke), lineWidth: 2)

        var screen = ctx
        screen.clip(to: Path(roundedRect: sh.rect, cornerRadius: sh.radius))
        screenContent(&screen)

        if !sh.isTablet {
            self.withOpacity(&ctx, 0.5) { layer in
                self.fillRoundedRect(&layer, x: sh.cx - 10, y: sh.y + 5.5, w: 20, h: 3.4, r: 1.7, color: p.bezelStroke)
            }
        }
        let barW = sh.isTablet ? 36.0 : 26.0
        let barH = sh.isTablet ? 2.2 : 2.4
        let barOp = sh.isTablet ? 0.50 : 0.55
        self.withOpacity(&ctx, barOp) { layer in
            self.fillRoundedRect(&layer, x: sh.cx - barW / 2, y: sh.y + sh.h - 5.5, w: barW, h: barH, r: barH / 2, color: barColor ?? p.bezelStroke)
        }
    }

    /// Every scene paints its glow screen through here, so a refused microphone never reaches the day sky.
    private static func drawSky(
        _ ctx: inout GraphicsContext,
        _ sky: GlowGuideSky,
        rect: CGRect,
        ripplePhase: Double,
        maxR: Double,
        p: ArtworkPalette
    ) {
        if sky == .night {
            self.drawNightSky(&ctx, rect: rect, p: p)
        } else {
            self.drawDaySky(&ctx, rect: rect, ripplePhase: ripplePhase, maxR: maxR, p: p)
        }
    }

    private static func drawAccessNotice(
        _ ctx: inout GraphicsContext,
        x: Double,
        y: Double,
        w: Double,
        h: Double,
        opacity: Double
    ) {
        self.withOpacity(&ctx, opacity) { layer in
            let pill = Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: 4)
            layer.fill(pill, with: .color(ArtworkPalette.noticeBg))
            layer.stroke(pill, with: .color(ArtworkPalette.noticeBorder), lineWidth: 0.9)
            let inner = w - 10
            let actionW = max(inner * 0.30, 8)
            let textW = max(inner - actionW - 4.5, 8)
            let barY = y + (h - 2.4) / 2
            var message = layer
            message.opacity *= 0.85
            self.fillRoundedRect(&message, x: x + 5, y: barY, w: textW, h: 2.4, r: 1.2, color: ArtworkPalette.noticeText)
            var action = layer
            action.opacity *= 0.95
            self.fillRoundedRect(&action, x: x + 5 + textW + 4.5, y: barY, w: actionW, h: 2.4, r: 1.2, color: ArtworkPalette.noticeAction)
        }
    }

    private static func drawDaySky(
        _ ctx: inout GraphicsContext,
        rect: CGRect,
        ripplePhase: Double,
        maxR: Double,
        p: ArtworkPalette
    ) {
        ctx.fill(Path(rect), with: .color(p.dayBg))
        if rect.width > 0 && rect.height > 0 {
            var gctx = ctx
            gctx.clip(to: Path(rect))
            gctx.translateBy(x: rect.minX + rect.width * 0.5, y: rect.minY + rect.height * 0.46)
            gctx.scaleBy(x: rect.width * 0.62, y: rect.height * 0.62)
            let gradient = Gradient(stops: [
                .init(color: p.dayWashA, location: 0),
                .init(color: p.dayWashB, location: 0.56),
                .init(color: ArtworkPalette.dayBgClear, location: 1),
            ])
            gctx.fill(
                Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2)),
                with: .radialGradient(gradient, center: .zero, startRadius: 0, endRadius: 1)
            )
        }
        let stars: [(Double, Double, Double)] = [
            (0.22, 0.28, 1.6),
            (0.74, 0.24, 1.3),
            (0.32, 0.68, 1.4),
            (0.78, 0.72, 1.7),
            (0.18, 0.56, 1.1),
            (0.62, 0.34, 1.1),
            (0.54, 0.78, 1.2),
        ]
        self.withOpacity(&ctx, 0.42) { layer in
            for (fx, fy, r) in stars {
                self.drawCircle(&layer, cx: rect.minX + rect.width * fx, cy: rect.minY + rect.height * fy, r: r, fill: p.dayStar)
            }
        }
        if maxR > 0 {
            for (ph, lineWidth) in [(ripplePhase, 1.5), (ripplePhase - 0.34, 1.2)] {
                guard ph > 0 && ph < 1 else { continue }
                let radius = 6 + T.easeOut(ph) * (maxR - 6)
                let alpha = sin(ph * Double.pi) * 0.62
                self.withOpacity(&ctx, alpha) { layer in
                    self.drawCircle(&layer, cx: rect.midX, cy: rect.midY, r: radius, fill: nil, stroke: p.dayRipple, strokeWidth: lineWidth)
                }
            }
        }
    }

    private static func drawNightSky(_ ctx: inout GraphicsContext, rect: CGRect, p: ArtworkPalette) {
        ctx.fill(Path(rect), with: .color(p.nightBg))
        let stars: [(Double, Double, Double, Double)] = [
            (0.16, 0.20, 1.1, 0.55),
            (0.34, 0.14, 0.9, 0.40),
            (0.68, 0.18, 1.2, 0.60),
            (0.84, 0.28, 0.95, 0.45),
            (0.20, 0.44, 1.0, 0.38),
            (0.82, 0.52, 1.1, 0.50),
            (0.28, 0.72, 0.9, 0.40),
            (0.72, 0.76, 1.0, 0.45),
        ]
        for (fx, fy, r, op) in stars {
            self.withOpacity(&ctx, op) { layer in
                self.drawCircle(&layer, cx: rect.minX + rect.width * fx, cy: rect.minY + rect.height * fy, r: r, fill: p.nightStar)
            }
        }
    }

    private static func drawHomeMock(_ ctx: inout GraphicsContext, sh: ShellFrame, p: ArtworkPalette) {
        ctx.fill(Path(sh.rect), with: .color(p.homeBg))
        if sh.isTablet {
            let colW = sh.w * 0.38
            self.fillRoundedRect(&ctx, x: sh.x + 8, y: sh.y + 10, w: colW - 22, h: 6, r: 3, color: p.homeTile)
            self.fillRoundedRect(&ctx, x: sh.x + 8, y: sh.y + 22, w: colW - 16, h: 22, r: 5, color: p.homeTile)
            self.fillRoundedRect(&ctx, x: sh.x + 8, y: sh.y + 49, w: colW - 16, h: 22, r: 5, color: p.homeTile2)
            self.fillRoundedRect(&ctx, x: sh.x + 8, y: sh.y + 76, w: colW - 16, h: 18, r: 5, color: p.homeTile)
            self.drawLine(&ctx, x1: sh.x + colW, y1: sh.y, x2: sh.x + colW, y2: sh.y + sh.h, color: p.homeLine, width: 1, cap: .butt)
            let rx = sh.x + colW + 12
            let rw = sh.w - colW - 24
            self.fillRoundedRect(&ctx, x: rx, y: sh.y + 14, w: rw * 0.48, h: 7, r: 3.5, color: p.homeTile)
            self.fillRoundedRect(&ctx, x: rx, y: sh.y + 28, w: rw, h: 34, r: 6, color: p.homeTile2)
            self.fillRoundedRect(&ctx, x: rx, y: sh.y + 68, w: rw * 0.78, h: 6, r: 3, color: p.homeTile)
            self.fillRoundedRect(&ctx, x: rx, y: sh.y + 80, w: rw * 0.60, h: 6, r: 3, color: p.homeTile)
            return
        }
        let pad = 9.0
        let topOff = 18.0
        self.fillRoundedRect(&ctx, x: sh.x + pad, y: sh.y + topOff, w: sh.w * 0.36, h: 5.5, r: 2.75, color: p.homeTile)
        self.fillRoundedRect(&ctx, x: sh.x + sh.w - pad - 18, y: sh.y + topOff, w: 18, h: 5.5, r: 2.75, color: p.homeTile)
        let gw = (sh.w - pad * 2 - 6) / 2
        self.fillRoundedRect(&ctx, x: sh.x + pad, y: sh.y + topOff + 13, w: gw, h: 28, r: 6, color: p.homeTile)
        self.fillRoundedRect(&ctx, x: sh.x + pad + gw + 6, y: sh.y + topOff + 13, w: gw, h: 28, r: 6, color: p.homeTile2)
        self.fillRoundedRect(&ctx, x: sh.x + pad, y: sh.y + topOff + 47, w: gw, h: 28, r: 6, color: p.homeTile2)
        self.fillRoundedRect(&ctx, x: sh.x + pad + gw + 6, y: sh.y + topOff + 47, w: gw, h: 28, r: 6, color: p.homeTile)
        self.fillRoundedRect(&ctx, x: sh.x + pad, y: sh.y + topOff + 81, w: sh.w - pad * 2, h: 22, r: 6, color: p.homeTile)
    }

    private static func drawCameraPill(
        _ ctx: inout GraphicsContext,
        x: Double,
        y: Double,
        scaleX: Double,
        scaleY: Double,
        mode: GlowGuideCamera,
        shadowOpacity: Double = 0,
        frontOnTop: Bool = false,
        bottomFlash: Double = 0,
        p: ArtworkPalette
    ) {
        var sub = ctx
        sub.translateBy(x: x, y: y)
        sub.scaleBy(x: scaleX, y: scaleY)

        if mode == .off {
            let cw = 16.0
            let ch = 23.6
            let closed = Path(roundedRect: CGRect(x: -cw / 2, y: -ch / 2, width: cw, height: ch), cornerRadius: cw / 2)
            sub.fill(closed, with: .color(p.closedBg))
            self.fillRoundedRect(&sub, x: -4.4, y: -2.4, w: 6.2, h: 4.8, r: 1, color: p.closedFg)
            var lens = Path()
            lens.move(to: CGPoint(x: 2.2, y: -1.2))
            lens.addLine(to: CGPoint(x: 4.8, y: -2.6))
            lens.addLine(to: CGPoint(x: 4.8, y: 2.6))
            lens.addLine(to: CGPoint(x: 2.2, y: 1.2))
            lens.closeSubpath()
            sub.fill(lens, with: .color(p.closedFg))
            self.drawLine(&sub, x1: -5, y1: 4.4, x2: 5, y2: -4.4, color: p.closedBg, width: 2.2)
            self.drawLine(&sub, x1: -4.6, y1: 4.0, x2: 4.6, y2: -4.0, color: p.closedFg, width: 1.1)
            return
        }

        let w = 28.0
        let h = 41.4
        let rect = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
        let capsule = Path(roundedRect: rect, cornerRadius: w / 2)

        if shadowOpacity > 0.001 {
            self.withOpacity(&sub, shadowOpacity) { layer in
                let shadow = Path(roundedRect: CGRect(x: -w / 2, y: -h / 2 + 3, width: w, height: h), cornerRadius: w / 2)
                layer.fill(shadow, with: .color(Color(red: 26 / 255, green: 26 / 255, blue: 26 / 255, opacity: 0.22)))
            }
        }

        var inner = sub
        inner.clip(to: capsule)
        switch mode {
        case .front:
            inner.fill(Path(rect), with: .color(p.frontBg))
            self.drawCircle(&inner, cx: 0, cy: -5, r: 5.2, fill: p.frontFg)
            var shoulders = Path()
            shoulders.move(to: CGPoint(x: -10.5, y: 14))
            shoulders.addCurve(to: CGPoint(x: 0, y: 3.2), control1: CGPoint(x: -10.5, y: 6.2), control2: CGPoint(x: -5.8, y: 3.2))
            shoulders.addCurve(to: CGPoint(x: 10.5, y: 14), control1: CGPoint(x: 5.8, y: 3.2), control2: CGPoint(x: 10.5, y: 6.2))
            shoulders.closeSubpath()
            inner.fill(shoulders, with: .color(p.frontFg))
        case .rear:
            inner.fill(Path(rect), with: .color(p.rearBg))
            self.drawCircle(&inner, cx: 5.5, cy: -9, r: 2.8, fill: p.rearSun)
            var hills = Path()
            hills.move(to: CGPoint(x: -15, y: 10))
            hills.addLine(to: CGPoint(x: -4, y: -3))
            hills.addLine(to: CGPoint(x: 4, y: 6))
            hills.addLine(to: CGPoint(x: 9, y: 1))
            hills.addLine(to: CGPoint(x: 15, y: 10))
            hills.addLine(to: CGPoint(x: 15, y: 22))
            hills.addLine(to: CGPoint(x: -15, y: 22))
            hills.closeSubpath()
            inner.fill(hills, with: .color(p.rearFg))
        case .both:
            var rear = inner
            var front = inner
            if frontOnTop {
                rear.translateBy(x: 0, y: h / 2)
                front.translateBy(x: 0, y: -h / 2)
            }
            rear.fill(Path(CGRect(x: -w / 2, y: -h / 2, width: w, height: h / 2)), with: .color(p.rearBg))
            self.drawCircle(&rear, cx: 5, cy: -14, r: 2.0, fill: p.rearSun)
            var hills = Path()
            hills.move(to: CGPoint(x: -14, y: -1))
            hills.addLine(to: CGPoint(x: -4, y: -10))
            hills.addLine(to: CGPoint(x: 3, y: -3))
            hills.addLine(to: CGPoint(x: 8, y: -7))
            hills.addLine(to: CGPoint(x: 14, y: -1))
            hills.closeSubpath()
            rear.fill(hills, with: .color(p.rearFg))
            front.fill(Path(CGRect(x: -w / 2, y: 0, width: w, height: h / 2)), with: .color(p.frontBg))
            self.drawCircle(&front, cx: 0, cy: 7.5, r: 3.4, fill: p.frontFg)
            var shoulders = Path()
            shoulders.move(to: CGPoint(x: -7.8, y: 20))
            shoulders.addCurve(to: CGPoint(x: 0, y: 12.2), control1: CGPoint(x: -7.8, y: 14.5), control2: CGPoint(x: -4.2, y: 12.2))
            shoulders.addCurve(to: CGPoint(x: 7.8, y: 20), control1: CGPoint(x: 4.2, y: 12.2), control2: CGPoint(x: 7.8, y: 14.5))
            shoulders.closeSubpath()
            front.fill(shoulders, with: .color(p.frontFg))
            self.drawLine(&inner, x1: -w / 2, y1: 0, x2: w / 2, y2: 0, color: p.pillRim, width: 1.1, cap: .butt)
        case .off:
            break
        }

        if bottomFlash > 0.001 {
            self.withOpacity(&inner, bottomFlash) { layer in
                layer.fill(Path(CGRect(x: -w / 2, y: 0, width: w, height: h / 2)), with: .color(Color(white: 1, opacity: 0.28)))
            }
        }
        sub.stroke(capsule, with: .color(p.pillRim), lineWidth: 1.4)
    }

    private static func drawTouchDisc(
        _ ctx: inout GraphicsContext,
        x: Double,
        y: Double,
        opacity: Double,
        scale: Double,
        ripplePhase: Double,
        onNight: Bool,
        p: ArtworkPalette
    ) {
        let op = T.clamp(opacity, 0, 1)
        guard op > 0.001 else { return }
        let fill = onNight ? p.touchFillNight : p.touchFillDay
        let stroke = onNight ? p.touchStrokeNight : p.touchStrokeDay
        self.withOpacity(&ctx, op) { layer in
            var sub = layer
            sub.translateBy(x: x, y: y)
            if ripplePhase > 0 && ripplePhase < 1 {
                let ripR = 8.5 + T.easeOut(ripplePhase) * 14
                self.withOpacity(&sub, (1 - ripplePhase) * 0.65) { rLayer in
                    self.drawCircle(&rLayer, cx: 0, cy: 0, r: ripR, fill: nil, stroke: stroke, strokeWidth: 1.6)
                }
            }
            var disc = sub
            disc.scaleBy(x: scale, y: scale)
            self.drawCircle(&disc, cx: 0, cy: 0, r: 8.5, fill: fill, stroke: stroke, strokeWidth: 1.8)
        }
    }

    private static func drawKeycapRow(
        _ ctx: inout GraphicsContext,
        cx: Double,
        y: Double,
        labels: [String],
        pressed: Double,
        p: ArtworkPalette
    ) {
        let h = 20.0
        let gap = 5.0
        let widths = labels.map { label -> Double in
            if label.count >= 6 { return 46 }
            if label.count >= 4 { return 34 }
            if label.count == 3 { return 28 }
            return 22
        }
        let total = widths.reduce(0, +) + gap * Double(max(0, labels.count - 1))
        var cur = cx - total / 2
        let dy = pressed * 2.0
        let hit = pressed > 0.35
        let capFill = hit ? p.keyHitBg : p.keyBg
        let capStroke = hit ? p.keyHitStroke : p.keyStroke
        let ink = hit ? p.keyHitInk : p.keyInk

        for (index, label) in labels.enumerated() {
            let w = widths[index]
            self.withOpacity(&ctx, 1 - pressed * 0.55) { layer in
                self.fillRoundedRect(&layer, x: cur, y: y + 2.5, w: w, h: h, r: 4.5, color: p.keyBevel)
            }
            let cap = Path(roundedRect: CGRect(x: cur, y: y + dy, width: w, height: h), cornerRadius: 4.5)
            ctx.fill(cap, with: .color(capFill))
            ctx.stroke(cap, with: .color(capStroke), lineWidth: 1.1)
            let fontSize: CGFloat = label.count > 2 ? 8.5 : 10.5
            let resolved = ctx.resolve(Text(verbatim: label).font(.system(size: fontSize, weight: .semibold)).foregroundStyle(ink))
            ctx.draw(resolved, at: CGPoint(x: cur + w / 2, y: y + h / 2 + 0.5 + dy), anchor: .center)
            cur += w + gap
        }
    }

    private static func drawMicPip(_ ctx: inout GraphicsContext, cx: Double, cy: Double, muted: Bool, p: ArtworkPalette) {
        let pill = Path(roundedRect: CGRect(x: cx - 14, y: cy - 10, width: 28, height: 20), cornerRadius: 10)
        ctx.fill(pill, with: .color(muted ? p.pipBg : p.pipOnBg))
        ctx.stroke(pill, with: .color(muted ? p.pipStroke : p.pipOnStroke), lineWidth: 1.2)
        let col = muted ? p.pipOffInk : p.pipOnInk
        self.fillRoundedRect(&ctx, x: cx - 2.3, y: cy - 5.2, w: 4.6, h: 7.4, r: 2.3, color: col)
        var arc = Path()
        arc.addRelativeArc(center: CGPoint(x: cx, y: cy - 0.5), radius: 4.4, startAngle: .radians(.pi), delta: .radians(-.pi))
        ctx.stroke(arc, with: .color(col), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
        self.drawLine(&ctx, x1: cx, y1: cy + 3.9, x2: cx, y2: cy + 6.0, color: col, width: 1.3)
        if muted {
            self.drawLine(&ctx, x1: cx - 5.8, y1: cy + 5.6, x2: cx + 5.8, y2: cy - 5.6, color: p.pipOffInk, width: 1.6)
        }
    }

    private static func drawKeyboard(_ ctx: inout GraphicsContext, x: Double, y: Double, w: Double, h: Double, p: ArtworkPalette) {
        ctx.fill(Path(CGRect(x: x, y: y, width: w, height: h)), with: .color(p.kbBg))
        let rows = [7, 6, 4]
        let padX = 5.0
        let padY = 5.0
        let rowH = (h - padY * 2 - 6) / 3
        for (r, count) in rows.enumerated() {
            let rw = w - padX * 2 - (r == 1 ? 8 : 0)
            let rx0 = x + (w - rw) / 2
            let ry = y + padY + Double(r) * (rowH + 3)
            if r == 2 {
                self.fillRoundedRect(&ctx, x: rx0, y: ry, w: rw * 0.18, h: rowH, r: 2, color: p.kbKey)
                self.fillRoundedRect(&ctx, x: rx0 + rw * 0.22, y: ry, w: rw * 0.56, h: rowH, r: 2, color: p.kbKey)
                self.fillRoundedRect(&ctx, x: rx0 + rw * 0.82, y: ry, w: rw * 0.18, h: rowH, r: 2, color: p.kbKey)
            } else {
                let kw = (rw - Double(count - 1) * 2.5) / Double(count)
                for i in 0..<count {
                    self.fillRoundedRect(&ctx, x: rx0 + Double(i) * (kw + 2.5), y: ry, w: kw, h: rowH, r: 2, color: p.kbKey)
                }
            }
        }
    }

    private static func drawArrowHead(
        _ ctx: inout GraphicsContext,
        x: Double,
        y: Double,
        angleDeg: Double,
        color: Color,
        size: Double
    ) {
        var sub = ctx
        sub.translateBy(x: x, y: y)
        sub.rotate(by: .degrees(angleDeg))
        var path = Path()
        path.move(to: CGPoint(x: -size, y: -size * 0.72))
        path.addLine(to: .zero)
        path.addLine(to: CGPoint(x: -size, y: size * 0.72))
        sub.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
    }

    private static func drawCircle(
        _ ctx: inout GraphicsContext,
        cx: Double,
        cy: Double,
        r: Double,
        fill: Color?,
        stroke: Color? = nil,
        strokeWidth: Double = 1
    ) {
        let path = Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        if let fill { ctx.fill(path, with: .color(fill)) }
        if let stroke { ctx.stroke(path, with: .color(stroke), lineWidth: strokeWidth) }
    }

    private static func fillRoundedRect(
        _ ctx: inout GraphicsContext,
        x: Double,
        y: Double,
        w: Double,
        h: Double,
        r: Double,
        color: Color
    ) {
        guard w > 0, h > 0 else { return }
        ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r), with: .color(color))
    }

    private static func drawLine(
        _ ctx: inout GraphicsContext,
        x1: Double,
        y1: Double,
        x2: Double,
        y2: Double,
        color: Color,
        width: Double,
        cap: CGLineCap = .round
    ) {
        var path = Path()
        path.move(to: CGPoint(x: x1, y: y1))
        path.addLine(to: CGPoint(x: x2, y: y2))
        ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: cap))
    }

    private static func drawDashedLine(
        _ ctx: inout GraphicsContext,
        x1: Double,
        y1: Double,
        x2: Double,
        y2: Double,
        color: Color,
        width: Double,
        dash: [CGFloat],
        cap: CGLineCap = .round
    ) {
        var path = Path()
        path.move(to: CGPoint(x: x1, y: y1))
        path.addLine(to: CGPoint(x: x2, y: y2))
        ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: cap, dash: dash))
    }

    private static func withOpacity(_ ctx: inout GraphicsContext, _ alpha: Double, _ draw: (inout GraphicsContext) -> Void) {
        let clamped = T.clamp(alpha, 0, 1)
        guard clamped > 0.001 else { return }
        if clamped >= 0.999 {
            var sub = ctx
            draw(&sub)
            return
        }
        var sub = ctx
        sub.opacity *= clamped
        sub.drawLayer { layer in
            draw(&layer)
        }
    }

    private static func withTranslation(_ ctx: inout GraphicsContext, dx: Double, dy: Double, _ draw: (inout GraphicsContext) -> Void) {
        var sub = ctx
        sub.translateBy(x: dx, y: dy)
        draw(&sub)
    }
}
