// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#if canImport(solstone_swift)
@testable import solstone_swift
#endif
import SwiftUI
import XCTest

/// The watch's wrist-down face (the bi-modal watch, 2026-09-23): only the sun arc's
/// dark row, over black. The day halo follows the time; the sun is the colour mark at the
/// chosen wrist-down peak of 0.50; the twilight glow and true dark are the dark row's.
nonisolated final class WatchSunArcDrawingTests: XCTestCase {
    // The watch's face, Series 11 46 mm, in points.
    private let placement = SunArcPlacement(size: CGSize(width: 208, height: 248), tipRadius: SunArc.phi * 208 / 2)
    // Denver, 2026-09-23, the reference's own sunrise and sunset.
    private let rise = 408.25991130150896
    private let set = 1135.6484964224096

    private func drawing(
        minutes: Double,
        blackGround: Bool = true
    ) -> (SunArcTime, SunArcCanvasDrawing) {
        let moment = SunArcBackgroundMoment.at(
            minutes: minutes,
            riseMinutes: self.rise,
            setMinutes: self.set,
            grounds: .dark,
            appearance: .dark
        )
        return (moment.time, moment.drawing(
            sceneSize: CGSize(width: 208, height: 248),
            blackGround: blackGround
        ).drawing)
    }

    func testTheDayHaloFollowsTheTimeWithNoCaptureGate() {
        for minutes in [600.0, 780, 1000] {
            let (time, drawing) = self.drawing(minutes: minutes)
            let halo = drawing.glow(.halo)
            XCTAssertNotNil(halo, "the halo is drawn by day at \(minutes)")
            let expected = SunArc.glowDayAlpha * SunArcEnvelope.value(at: time.t) * (1 - time.night)
            XCTAssertEqual(halo?.alpha ?? -1, expected, accuracy: 1e-9)
            XCTAssertEqual(halo?.radius ?? 0, SunArc.phi * self.placement.tipRadius, accuracy: 1e-9)
            XCTAssertEqual(halo?.center, self.placement.position(at: time.t))
        }
        XCTAssertNil(self.drawing(minutes: 1320).1.glow(.halo), "no halo at night")
    }

    func testTheTwilightGlowAtDuskPlusFifteen() {
        for minutes in [1136.0, 1181, 1320, 330] {
            XCTAssertNotNil(self.drawing(minutes: minutes).1.glow(.twilight), "twilight glow at \(minutes)")
        }
        // dusk + 15: the dark row's gold-to-orange, φ²R, 0.62 × w.
        let glow = self.drawing(minutes: 1181).1.glow(.twilight)
        XCTAssertEqual(glow?.radius ?? 0, SunArc.twilightRadiusRatio * self.placement.tipRadius, accuracy: 1e-9)
        XCTAssertEqual(glow?.alpha ?? 0, 0.62 * 0.993676, accuracy: 0.001)
        XCTAssertEqual(glow?.colorHex, "#F8B836")
    }

    func testTheWristDownFaceIsBlackAtEveryHour() {
        for minutes in stride(from: 0.0, to: 1440, by: 15) {
            XCTAssertEqual(self.drawing(minutes: minutes).1.groundHex, "#000000", "at \(minutes)")
        }
        // True dark: black and nothing else.
        let deep = self.drawing(minutes: 60).1
        XCTAssertTrue(deep.glows.isEmpty)
        XCTAssertFalse(deep.drawSun)
    }

    func testTheSunIsTheColourMarkAtTheWristDownPeak() {
        XCTAssertEqual(SunArc.wristDownSunPeak, 0.50)
        XCTAssertEqual(SunArc.peakOpacityDark, 0.20, "the phone's dark row is unchanged")
        let (_, midday) = self.drawing(minutes: 780)
        XCTAssertTrue(midday.drawSun)
        XCTAssertEqual(midday.sunOpacity, SunArc.wristDownSunPeak, accuracy: 1e-9)
        XCTAssertEqual(midday.beamHex, SunArc.goldHex)
        XCTAssertEqual(midday.ringHex, SunArc.orangeHex)

        let (_, night) = self.drawing(minutes: 1320)
        XCTAssertFalse(night.drawSun)
        XCTAssertEqual(night.sunOpacity, 0)
    }

    func testBlackGroundChangesOnlyTheGround() {
        // The retired 09-22 rule drew the sun off and capped every glow at 0.12. Now both glows
        // are exactly the dark row's; the ground is black and the sun peaks at 0.50, not 0.20.
        for minutes in [780.0, 1136, 1181, 1320, 60, 330] {
            let (_, lit) = self.drawing(minutes: minutes, blackGround: false)
            let (_, black) = self.drawing(minutes: minutes)
            XCTAssertEqual(black.glows, lit.glows, "at \(minutes)")
            XCTAssertEqual(black.sunOpacity, lit.sunOpacity * SunArc.wristDownSunPeak / SunArc.peakOpacityDark, accuracy: 1e-12)
            XCTAssertEqual(black.drawSun, lit.drawSun)
        }
        // Midday: the sun is up at the wrist-down peak and the halo is its full 0.22.
        let midday = self.drawing(minutes: 780).1
        XCTAssertTrue(midday.drawSun)
        XCTAssertEqual(midday.sunOpacity, SunArc.wristDownSunPeak, accuracy: 1e-9)
        XCTAssertEqual(midday.glow(.halo)?.alpha ?? 0, 0.22, accuracy: 1e-9)
        // Dusk + 15: the twilight glow at its full 0.62 × w, not capped.
        XCTAssertEqual(self.drawing(minutes: 1181).1.glow(.twilight)?.alpha ?? 0, 0.62 * 0.993676, accuracy: 0.001)
        // 22:00: no sun, the evening glow still on.
        let late = self.drawing(minutes: 1320).1
        XCTAssertFalse(late.drawSun)
        XCTAssertNotNil(late.glow(.twilight))
    }

    func testIOSDrawsTheOwnersAppearance() {
        let denverTZ = TimeZone(identifier: "America/Denver")!
        let palette = SunArcGroundPalette(lightDayHex: "#FCF3E4")
        let sceneSize = CGSize(width: 400, height: 800)
        let placement = SunArcPlacement(size: sceneSize, tipRadius: SunArc.phi * 400 / 2)
        for instant: TimeInterval in [1_789_820_040, 1_789_843_980, 1_789_876_800] {
            for appearance in [SunArcAppearance.light, .dark] {
                let moment = SunArcBackgroundMoment.resolve(
                    date: Date(timeIntervalSince1970: instant),
                    timeZone: denverTZ,
                    palette: palette,
                    appearance: appearance,
                    presentationCoordinate: nil
                )
                let drawing = sunArcCanvasDrawing(
                    time: moment.time,
                    envelope: moment.envelope,
                    twilight: moment.twilight,
                    placement: placement,
                    grounds: moment.grounds,
                    appearance: moment.appearance
                )
                XCTAssertEqual(drawing.groundHex, moment.groundHex)
                XCTAssertEqual(moment.grounds, appearance == .light ? SunArcGrounds.light(day: "#FCF3E4") : .dark)
                let onVisible = moment.time.t > -0.02 && moment.time.t < 1.02
                if moment.time.night < 1, onVisible {
                    XCTAssertNotNil(drawing.glow(.halo), "iOS draws the halo by day")
                }
                let peak = appearance == .light ? SunArc.peakOpacityLight : SunArc.peakOpacityDark
                let expectedOpacity = onVisible ? peak * moment.envelope * (1 - moment.time.night) : 0
                XCTAssertEqual(drawing.sunOpacity, expectedOpacity, accuracy: 1e-6)
            }
        }
    }

    func testSunArcMarkTransformAndScaledRingLineWidth() {
        let center = CGPoint(x: 132.5, y: 94.0)
        let diameter = SunArc.phi * 208.0
        let transform = SunArcMark.transform(center: center, diameter: diameter)

        let mappedCenter = SunArcMark.center.applying(transform)
        XCTAssertEqual(mappedCenter.x, center.x, accuracy: 1e-9)
        XCTAssertEqual(mappedCenter.y, center.y, accuracy: 1e-9)

        // All ten beam tips sit at Euclidean distance diameter / 2 from center.
        let tipRadiusMarkSpace = Double(SunArcMark.span) / 2
        for index in 0..<10 {
            let radians = Double(index) * 36.0 * .pi / 180.0
            let markTip = CGPoint(
                x: Double(SunArcMark.center.x) + tipRadiusMarkSpace * sin(radians),
                y: Double(SunArcMark.center.y) - tipRadiusMarkSpace * cos(radians)
            )
            let sceneTip = markTip.applying(transform)
            let distance = hypot(sceneTip.x - center.x, sceneTip.y - center.y)
            XCTAssertEqual(distance, diameter / 2, accuracy: 1e-6, "beam \(index) tip radius")
        }

        // Beams at 0° and 180° establish the exact vertical bounding extent center.y ± diameter / 2.
        let beamsBounds = SunArcMark.beamsPath().applying(transform).boundingRect
        XCTAssertEqual(beamsBounds.minY, center.y - diameter / 2, accuracy: 1e-4)
        XCTAssertEqual(beamsBounds.maxY, center.y + diameter / 2, accuracy: 1e-4)
        XCTAssertEqual(beamsBounds.midX, center.x, accuracy: 1e-4)

        // Ring path maps centered at center with scaled radius and scaled stroke width.
        let expectedRingRadius = Double(SunArcMark.ringRadius) * diameter / Double(SunArcMark.span)
        let ringBounds = SunArcMark.ringPath().applying(transform).boundingRect
        XCTAssertEqual(ringBounds.midX, center.x, accuracy: 1e-6)
        XCTAssertEqual(ringBounds.midY, center.y, accuracy: 1e-6)
        XCTAssertEqual(ringBounds.width, expectedRingRadius * 2, accuracy: 1e-6)
        XCTAssertEqual(ringBounds.height, expectedRingRadius * 2, accuracy: 1e-6)

        let expectedRingLineWidth = Double(SunArcMark.ringLineWidth) * diameter / Double(SunArcMark.span)
        XCTAssertEqual(SunArcMark.scaledRingLineWidth(diameter: diameter), expectedRingLineWidth, accuracy: 1e-9)
        XCTAssertGreaterThan(SunArcMark.scaledRingLineWidth(diameter: diameter), 20)
    }

    func testPresentationCoordinateUpdateFilter() {
        let denver = SunArcCoordinate(latitude: 39.7392, longitude: -104.9903)
        let nearby = SunArcCoordinate(latitude: 39.7892, longitude: -105.0803) // +0.05°, -0.09°
        let movedLat = SunArcCoordinate(latitude: 39.85, longitude: -104.9903) // +0.11°
        let movedLon = SunArcCoordinate(latitude: 39.7392, longitude: -105.10) // -0.11°

        XCTAssertFalse(SunArcCoordinate.shouldUpdatePresentation(from: nil, to: nil))
        XCTAssertTrue(SunArcCoordinate.shouldUpdatePresentation(from: nil, to: denver))
        XCTAssertTrue(SunArcCoordinate.shouldUpdatePresentation(from: denver, to: nil))
        XCTAssertFalse(SunArcCoordinate.shouldUpdatePresentation(from: denver, to: denver))
        XCTAssertFalse(SunArcCoordinate.shouldUpdatePresentation(from: denver, to: nearby))
        XCTAssertTrue(SunArcCoordinate.shouldUpdatePresentation(from: denver, to: movedLat))
        XCTAssertTrue(SunArcCoordinate.shouldUpdatePresentation(from: denver, to: movedLon))

        // Exact inclusive boundary using representable dyadic fractions (0.125 = 1/8).
        let origin = SunArcCoordinate(latitude: 40.0, longitude: -105.0)
        XCTAssertTrue(SunArcCoordinate.shouldUpdatePresentation(
            from: origin,
            to: SunArcCoordinate(latitude: 40.125, longitude: -105.0),
            thresholdDegrees: 0.125
        ))
        XCTAssertTrue(SunArcCoordinate.shouldUpdatePresentation(
            from: origin,
            to: SunArcCoordinate(latitude: 40.0, longitude: -105.125),
            thresholdDegrees: 0.125
        ))
    }

    func testWatchSunArcRenderSpecAcrossDaytimeWristUpAndWristDown() {
        let denverTZ = TimeZone(identifier: "America/Denver")!
        let palette = SunArcGroundPalette()

        // Daytime (midday, night == 0): night sky and live meteors are off regardless of wrist or scene phase.
        let midday = SunArcBackgroundMoment.resolve(
            date: Date(timeIntervalSince1970: 1_789_843_980),
            timeZone: denverTZ,
            palette: palette,
            appearance: .dark,
            presentationCoordinate: nil
        )
        XCTAssertEqual(midday.time.night, 0)
        for blackGround in [false, true] {
            for usesDebug in [false, true] {
                let spec = WatchSunArcRenderSpec.resolve(
                    moment: midday,
                    blackGround: blackGround,
                    usesDebugScene: usesDebug
                )
                XCTAssertFalse(spec.showsNightSky)
                XCTAssertFalse(spec.allowsLiveClock)
                XCTAssertEqual(spec.clockMinute, 0)
                XCTAssertFalse(WatchSunArcRenderSpec.liveMeteorsEnabled(
                    night: midday.time.night,
                    blackGround: blackGround,
                    usesDebugScene: usesDebug,
                    sceneActive: true
                ))
            }
        }

        // Solar midnight + 30 s (00:52:30): distinct floored minute (52.0) vs meteorMinutes (52.5).
        var components = DateComponents()
        components.year = 2026
        components.month = 9
        components.day = 23
        components.hour = 0
        components.minute = 52
        components.second = 30
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = denverTZ
        let midnightHalf = calendar.date(from: components)!
        let nightMoment = SunArcBackgroundMoment.resolve(
            date: midnightHalf,
            timeZone: denverTZ,
            palette: palette,
            appearance: .dark,
            presentationCoordinate: nil
        )
        XCTAssertGreaterThan(nightMoment.time.night, 0)
        XCTAssertEqual(nightMoment.time.minutes, 52.0, accuracy: 1e-9)
        XCTAssertEqual(nightMoment.meteorMinutes ?? -1, 52.5, accuracy: 1e-9)

        // Wrist up, live scene: night sky on, live meteors permitted, unquantized minute preserved.
        let wristUpLive = WatchSunArcRenderSpec.resolve(
            moment: nightMoment,
            blackGround: false,
            usesDebugScene: false
        )
        XCTAssertTrue(wristUpLive.showsNightSky)
        XCTAssertTrue(wristUpLive.allowsLiveClock)
        XCTAssertEqual(wristUpLive.nightMinute, 52.5, accuracy: 1e-9)
        XCTAssertEqual(wristUpLive.clockMinute, 52.5, accuracy: 1e-9)
        XCTAssertTrue(WatchSunArcRenderSpec.liveMeteorsEnabled(
            night: nightMoment.time.night,
            blackGround: false,
            usesDebugScene: false,
            sceneActive: true
        ))
        XCTAssertFalse(WatchSunArcRenderSpec.liveMeteorsEnabled(
            night: nightMoment.time.night,
            blackGround: false,
            usesDebugScene: false,
            sceneActive: false
        ))

        // Wrist up with debug scene: night sky stays visible, live meteor clock stays off.
        let wristUpDebug = WatchSunArcRenderSpec.resolve(
            moment: nightMoment,
            blackGround: false,
            usesDebugScene: true
        )
        XCTAssertTrue(wristUpDebug.showsNightSky)
        XCTAssertFalse(wristUpDebug.allowsLiveClock)
        XCTAssertEqual(wristUpDebug.clockMinute, 0)
        XCTAssertFalse(WatchSunArcRenderSpec.liveMeteorsEnabled(
            night: nightMoment.time.night,
            blackGround: false,
            usesDebugScene: true,
            sceneActive: true
        ))

        // Wrist down: night sky stays visible regardless of scene phase, minute is quantized, live meteors off.
        let wristDown = WatchSunArcRenderSpec.resolve(
            moment: nightMoment,
            blackGround: true,
            usesDebugScene: false
        )
        XCTAssertTrue(wristDown.showsNightSky)
        XCTAssertFalse(wristDown.allowsLiveClock)
        XCTAssertEqual(wristDown.nightMinute, 52.0, accuracy: 1e-9)
        XCTAssertEqual(wristDown.clockMinute, 0)
        XCTAssertFalse(WatchSunArcRenderSpec.liveMeteorsEnabled(
            night: nightMoment.time.night,
            blackGround: true,
            usesDebugScene: false,
            sceneActive: true
        ))
        XCTAssertFalse(WatchSunArcRenderSpec.liveMeteorsEnabled(
            night: nightMoment.time.night,
            blackGround: true,
            usesDebugScene: false,
            sceneActive: false
        ))
    }
}
