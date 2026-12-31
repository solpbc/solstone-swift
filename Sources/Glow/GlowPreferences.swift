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
    var lastMode: GlowStartMode?
    var preferredMode: GlowStartMode { self.lastMode ?? .voice }

    static let didChangeNotification = Notification.Name("GlowPreferencesDidChange")

    /// Writes over `current` only what changed between `base` and `edited`. The settings page and an
    /// open glow each hold a copy, and neither may put back what the other has saved since.
    static func applying(changesFrom base: Self, to edited: Self, over current: Self) -> Self {
        var merged = current
        func take<Value: Equatable>(_ field: WritableKeyPath<Self, Value>) {
            if edited[keyPath: field] != base[keyPath: field] { merged[keyPath: field] = edited[keyPath: field] }
        }
        take(\.scene)
        take(\.sensitivity)
        take(\.brightness)
        take(\.keyboardPeak)
        take(\.microphone)
        take(\.bubbleWidth)
        take(\.location)
        take(\.lastMode)
        // Off, or which camera, is one choice.
        if edited.bubbleMuted != base.bubbleMuted || edited.cameraLayout != base.cameraLayout {
            merged.bubbleMuted = edited.bubbleMuted
            merged.cameraLayout = edited.cameraLayout
        }
        return merged
    }

    private static var controls: URL {
        URL.applicationSupportDirectory.appendingPathComponent("glow-controls.json")
    }

    static func load(from file: URL? = nil) -> Self {
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file ?? Self.controls))
        } catch CocoaError.fileReadNoSuchFile {
            return Self()
        } catch {
            // Never turn a camera back on because saved controls are unreadable.
            var fallback = Self()
            fallback.bubbleMuted = true
            fallback.lastMode = nil
            return fallback
        }
    }

    private static let pickedSceneKey = "glow.pickedScene"

    /// The picked scene, for the watch. The saved controls can't be read while the device is
    /// locked, so the last pick that could be read stands in for them. Nil when none ever was.
    static func pickedScene(from file: URL? = nil, defaults: UserDefaults = .standard) -> GlowScene? {
        do {
            let data = try Data(contentsOf: file ?? Self.controls)
            let scene = try JSONDecoder().decode(Self.self, from: data).scene ?? .stars
            defaults.set(scene.rawValue, forKey: Self.pickedSceneKey)
            return scene
        } catch CocoaError.fileReadNoSuchFile {
            return .stars
        } catch {
            return defaults.string(forKey: Self.pickedSceneKey).flatMap(GlowScene.init(rawValue:))
        }
    }

    @discardableResult
    func save(to file: URL? = nil) -> Bool {
        let url = file ?? Self.controls
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtection])
            if file == nil {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
            return true
        } catch {
            return false
        }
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
