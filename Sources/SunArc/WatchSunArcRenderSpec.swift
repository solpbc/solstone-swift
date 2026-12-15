// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// Pure watch-background rendering policy shared between `WatchSunArcBackground` and tests.
///
/// Watch Always On renders the face while `scenePhase` is `.background` and after WatchKit
/// delivers `onDisappear` during active background audio sessions. Night-sky visibility therefore
/// follows astronomical night (`moment.time.night > 0`) rather than view lifecycle state, while
/// live 60 fps meteor animation runs only when the wrist is up and the scene is active.
nonisolated struct WatchSunArcRenderSpec: Equatable, Sendable {
    /// Whether the static night layer (stars, aurora, and wrist-down still meteor trails) renders.
    let showsNightSky: Bool
    /// Minute passed to `NightSkyView`: quantized on wrist-down so the raster cache never busts
    /// mid-minute, precise while wrist-up so live meteors align with the clock.
    let nightMinute: Double
    /// Whether live 60 fps meteor animation is permitted when the scene is active.
    let allowsLiveClock: Bool
    /// Minute passed to the isolated `NightSkyClock`: `0` when live meteors cannot run so its
    /// task identity stays stable across daytime and wrist-down minute ticks.
    let clockMinute: Double

    static func resolve(
        moment: SunArcBackgroundMoment,
        blackGround: Bool,
        usesDebugScene: Bool
    ) -> WatchSunArcRenderSpec {
        let showsNightSky = moment.time.night > 0
        let nightMinute = blackGround
            ? moment.time.minutes
            : (moment.meteorMinutes ?? moment.time.minutes)
        let allowsLiveClock = showsNightSky && !blackGround && !usesDebugScene
        let clockMinute = allowsLiveClock ? nightMinute : 0
        return WatchSunArcRenderSpec(
            showsNightSky: showsNightSky,
            nightMinute: nightMinute,
            allowsLiveClock: allowsLiveClock,
            clockMinute: clockMinute
        )
    }

    /// Whether the isolated scene-phase observer should run the live meteor animation task.
    static func liveMeteorsEnabled(
        night: Double,
        blackGround: Bool,
        usesDebugScene: Bool,
        sceneActive: Bool
    ) -> Bool {
        night > 0 && !blackGround && !usesDebugScene && sceneActive
    }
}
