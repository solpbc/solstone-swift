// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreMotion
import Foundation
import Observation

/// Pure geometry helper distinguishing a lowered/turned-away wrist from an idle
/// Always-On screen dim while the owner still holds their watch up.
nonisolated struct WatchGlowWristPose: Sendable {
    nonisolated struct Gravity: Equatable, Sendable {
        let x: Double
        let y: Double
        let z: Double

        var normalized: Gravity? {
            let len = (self.x * self.x + self.y * self.y + self.z * self.z).squareRoot()
            guard len > 0.2 else { return nil }
            return Gravity(x: self.x / len, y: self.y / len, z: self.z / len)
        }

        func dot(_ other: Gravity) -> Double {
            self.x * other.x + self.y * other.y + self.z * other.z
        }
    }

    /// Watch glass faces up/toward the owner when `z < 0` (`-1` flat up, `-0.71` at 45 deg,
    /// `-0.26` at 75 deg upright). Returns `true` when the watch is physically lowered or
    /// turned away rather than merely idle-dimmed in the raised pose.
    static func isWristDown(current: Gravity, openedAt: Gravity?) -> Bool {
        guard let cur = current.normalized else { return false }
        if cur.z > 0.25 { return true }
        if let base = openedAt?.normalized {
            let cosine = min(1.0, max(-1.0, cur.dot(base)))
            let angleDeg = acos(cosine) * 180.0 / .pi
            if angleDeg > 38.0 && cur.z > -0.35 {
                return true
            }
        }
        return false
    }
}

/// Samples device gravity at 5 Hz ONLY while Watch Glow is open so a 15-second watchOS
/// idle screen dim does not dismiss Glow while the wrist is still up, whereas lowering
/// the wrist ends Glow cleanly.
@MainActor
@Observable
final class WatchGlowWristMonitor {
    @ObservationIgnored private let manager = CMMotionManager()
    @ObservationIgnored private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "app.solstone.swift.watch.glow.wrist"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    @ObservationIgnored private var openedAt: WatchGlowWristPose.Gravity?
    @ObservationIgnored private var latest: WatchGlowWristPose.Gravity?
    @ObservationIgnored private var consecutiveDown = 0
    @ObservationIgnored private var onWristDown: (@MainActor () -> Void)?
    @ObservationIgnored private var active = false

    /// Forms `CMDeviceMotionHandler` in a `nonisolated` context. CoreMotion invokes this
    /// unannotated Objective-C block on a background `OperationQueue`; forming the closure
    /// inside `@MainActor` `start` inserts a runtime MainActor executor check that traps on
    /// the first hardware sample.
    nonisolated static func makeDeviceMotionHandler(
        onGravity: @escaping @Sendable (WatchGlowWristPose.Gravity) -> Void
    ) -> CMDeviceMotionHandler {
        { motion, _ in
            guard let g = motion?.gravity else { return }
            onGravity(WatchGlowWristPose.Gravity(x: g.x, y: g.y, z: g.z))
        }
    }

    func start(onWristDown: @escaping @MainActor () -> Void) {
        self.stop()
        self.onWristDown = onWristDown
        guard self.manager.isDeviceMotionAvailable else { return }
        self.active = true
        self.manager.deviceMotionUpdateInterval = 0.2
        let handler = Self.makeDeviceMotionHandler { [weak self] sample in
            Task { @MainActor [weak self] in
                self?.ingest(sample)
            }
        }
        self.manager.startDeviceMotionUpdates(to: self.queue, withHandler: handler)
    }

    func checkOnDim() {
        guard self.active, let latest = self.latest else { return }
        if WatchGlowWristPose.isWristDown(current: latest, openedAt: self.openedAt) {
            self.triggerDown()
        }
    }

    func stop() {
        self.active = false
        self.openedAt = nil
        self.latest = nil
        self.consecutiveDown = 0
        self.onWristDown = nil
        if self.manager.isDeviceMotionActive {
            self.manager.stopDeviceMotionUpdates()
        }
    }

    func ingest(_ sample: WatchGlowWristPose.Gravity) {
        guard self.active else { return }
        self.latest = sample
        if self.openedAt == nil {
            self.openedAt = sample
            return
        }
        if WatchGlowWristPose.isWristDown(current: sample, openedAt: self.openedAt) {
            self.consecutiveDown += 1
            if self.consecutiveDown >= 2 {
                self.triggerDown()
            }
        } else {
            self.consecutiveDown = 0
        }
    }

    private func triggerDown() {
        let handler = self.onWristDown
        self.stop()
        handler?()
    }
}
