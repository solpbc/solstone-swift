// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// Tracks the reversible Watch Glow curtain reveal coordinate (`0` = Home, `1` = Glow)
/// using a monotonic clock (`WatchCaptureMonotonicClock`) with zero boot-time APIs.
nonisolated struct WatchGlowCurtainMotion: Sendable {
    private(set) var open = false
    private(set) var position = 0.0
    private var dragOrigin: Double?
    private var landing: Landing?
    private var tug: Tug?
    private var lastTurn: TimeInterval?
    private var closingTurn = false

    var moving: Bool { self.landing != nil || self.tug != nil }
    var dragging: Bool { self.dragOrigin != nil }

    private nonisolated struct Landing: Sendable {
        static let curve = UnitCurve.bezier(
            startControlPoint: .init(x: 0.27, y: 0.56),
            endControlPoint: .init(x: 0.27, y: 0.89)
        )
        let start: Double
        let end: Double
        let began: TimeInterval
        let duration: Double

        func value(_ now: TimeInterval) -> Double {
            let t = max(0, (now - self.began) / self.duration)
            if t >= 1 { return self.end }
            return self.start + (self.end - self.start) * Self.curve.value(at: t)
        }
    }

    private nonisolated struct Tug: Sendable {
        let amount: Double
        let speed: Double
        let time: TimeInterval
        let steady: TimeInterval
        var duration: Double { 0.15 + 0.14 * self.amount }

        func displacement(_ now: TimeInterval) -> Double {
            let t = min(1, max(0, (now - self.time) / self.duration))
            let distance = 0.18 * pow(self.amount, 1.55)
            let momentum = min(distance, max(-distance, self.speed * self.duration))
            return (1 - t) * (1 - t) * (distance * (1 + 2 * t) + momentum * t)
        }
    }

    mutating func tick(_ now: TimeInterval) {
        guard self.moving else { return }
        let rest = self.open ? 1.0 : 0.0
        let base = self.landing?.value(now) ?? rest
        if let landing, now >= landing.began + landing.duration { self.landing = nil }
        let edge = self.tug?.displacement(now) ?? 0
        if let tug, now >= tug.time + tug.duration { self.tug = nil }
        self.position = min(1, max(0, base + (self.open ? -edge : edge)))
    }

    mutating func drag(_ translation: Double, at now: TimeInterval) {
        if self.dragOrigin == nil {
            self.tick(now)
            self.dragOrigin = self.position
            self.landing = nil
            self.tug = nil
            self.idle()
        }
        guard let origin = self.dragOrigin else { return }
        self.position = min(1, max(0, origin + translation))
    }

    mutating func release(velocity: Double?, at now: TimeInterval) {
        guard let origin = self.dragOrigin else { return }
        self.dragOrigin = nil
        if self.position <= 0 && !self.open { return }
        let distance = self.open ? 1 - self.position : self.position
        let speed = (self.open ? -1.0 : 1.0) * (velocity ?? 0)
        // Closing takes less than opening. A thumb slows before it lifts and starts at the edge, so
        // a swipe up of a quarter of the face is a decision; a pull that opens a microphone needs more.
        let far = self.open ? 0.22 : 0.42
        let fast = self.open ? 0.6 : 1.5
        let flick = origin >= 0 && distance > 0.1 && speed > fast
        // A cancelled pull never opens a microphone. A cancelled swipe up still meant to close.
        let commit = velocity == nil ? self.open && distance > 0.15 : distance > far || flick
        self.settle(commit: commit, at: now)
    }

    mutating func idle() {
        self.closingTurn = false
        self.lastTurn = nil
    }

    mutating func openNow(at now: TimeInterval) {
        self.dragOrigin = nil
        self.landing = nil
        self.tug = nil
        self.closingTurn = false
        self.lastTurn = nil
        self.open = true
        self.position = 1
    }

    mutating func closeAnimated(at now: TimeInterval) {
        self.dragOrigin = nil
        self.tug = nil
        self.closingTurn = false
        self.lastTurn = nil
        if self.open {
            self.settle(commit: true, at: now)
        } else {
            self.position = 0
            self.landing = nil
        }
    }

    mutating func resetClosed() {
        self = WatchGlowCurtainMotion()
    }

    mutating func turn(_ delta: Double, velocity: Double, at now: TimeInterval) {
        guard !self.dragging,
              abs(delta) >= 0.025 || (abs(delta) >= 0.003 && abs(velocity) > 0.1)
        else { return }
        self.tick(now)
        let dt = now - (self.lastTurn ?? now)
        self.lastTurn = now
        if delta < 0 || dt > 0.09 { self.closingTurn = false }
        if self.closingTurn { return }
        let step = self.open ? delta : -delta
        let threshold = self.open ? 3.1 : 9.4
        var previous = self.tug?.amount ?? 0
        if let tug, now - tug.time > 0.04 {
            previous = pow(tug.displacement(now) / 0.18, 1 / 1.55)
        }
        let amount = max(0, previous + step / threshold)
        if amount == 0 {
            self.tug = nil
            if self.landing == nil {
                self.position = self.open ? 1 : 0
            } else {
                self.tick(now)
            }
            return
        }
        var steady = 0.0
        if step > 0, dt <= 0.05, abs(velocity) <= 1.4 {
            steady = (self.tug?.steady ?? 0) + min(dt, step / 1.5)
        }
        let speed = 0.28 * sqrt(amount) * (amount - previous) / max(dt, 1.0 / 60)
        self.tug = Tug(amount: min(amount, 1), speed: speed, time: now, steady: steady)
        self.tick(now)
        if amount >= 1 || (steady >= 0.85 && amount >= 0.22) {
            self.closingTurn = self.open
            self.settle(commit: true, at: now)
        }
    }

    private mutating func settle(commit: Bool, at now: TimeInterval) {
        if commit { self.open.toggle() }
        self.tug = nil
        self.landing = Landing(
            start: self.position,
            end: self.open ? 1 : 0,
            began: now,
            duration: commit ? 0.42 : 0.22
        )
    }
}
