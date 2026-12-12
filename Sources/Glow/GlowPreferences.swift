// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import UIKit

enum PillCameras: String, Codable {
    case rear, front, frontAboveRear, rearAboveFront

    var primaryFront: Bool { self == .front || self == .frontAboveRear }
    var split: Bool { self == .frontAboveRear || self == .rearAboveFront }
    func tapping(topHalf: Bool, supportsDual: Bool) -> Self {
        if split { return topHalf == primaryFront ? .front : .rear }
        if supportsDual { return primaryFront ? .frontAboveRear : .rearAboveFront }
        return primaryFront ? .rear : .front
    }
}

// Only control settings live here. Draft text and sensor signals belong to the visible session.
struct GlowPreferences: Equatable, Codable {
    var scene: GlowScene?
    // Optional so older control snapshots still decode.
    private var sensitivity: Float?
    var voiceSensitivity: Float {
        get { sensitivity ?? 3 }
        set { sensitivity = newValue.isFinite ? min(8,max(0.5,newValue)) : nil }
    }
    private var brightness: Float?
    var voiceBrightness: Float {
        get { brightness ?? 1 }
        set { brightness = newValue.isFinite ? min(1,max(0.2,newValue)) : nil }
    }
    private var keyboardPeak: Float?
    var keyboardBrightness: Float {
        get { keyboardPeak ?? 0.35 }
        set { keyboardPeak = newValue.isFinite ? min(1,max(0,newValue)) : nil }
    }
    var bubbleMuted = false
    var microphone: String?
    var cameraLayout: PillCameras? = .front
    var cameras: PillCameras { cameraLayout ?? .front }
    var bubbleWidth: CGFloat?, location: CGPoint?
    private static let key = "glow.controls.v2"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey:key),
              let value = try? JSONDecoder().decode(Self.self,from:data) else { return Self() }
        return value
    }
    @discardableResult
    func save(to defaults: UserDefaults = .standard) -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        defaults.set(data, forKey: Self.key)
        return defaults.data(forKey: Self.key) == data
    }
}

struct PillGeometry {
    let area: CGRect
    let aspect: CGFloat = 1.48
    var maximum: CGFloat { min(area.width * 0.86, area.height * 0.82 / aspect) }
    var minimum: CGFloat { min(104, maximum) }
    var initial: CGFloat { min(maximum, max(minimum, min(220, max(136, area.width * 0.32)))) }
    func frame(width: CGFloat?, muted: Bool, location: CGPoint?) -> CGRect {
        let w = muted ? min(56, maximum) : min(maximum,max(minimum,width ?? initial))
        let h = w * aspect
        let p = location ?? CGPoint(x:1,y:0)
        return CGRect(x:area.minX + min(1,max(0,p.x)) * (area.width-w),
                      y:area.minY + min(1,max(0,p.y)) * (area.height-h),width:w,height:h)
    }
    func location(center: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(x:min(1,max(0,(center.x-size.width/2-area.minX)/max(1,area.width-size.width))),
                y:min(1,max(0,(center.y-size.height/2-area.minY)/max(1,area.height-size.height))))
    }
}
