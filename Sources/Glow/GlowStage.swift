// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import UIKit
import WebKit

/// Only these native signals can be forwarded to the sealed page.
enum GlowSignal {
    enum Edit: String { case caret, key, clear }
    enum Phase: String { case peeking, active, quiesced }

    case state(typing: Bool, pill: CGRect?, safe: UIEdgeInsets, keyboard: CGFloat, voice: Float, keys: Float, reduced: Bool)
    case voice(Float)
    case typing(Edit, caret: CGRect?, zone: CGRect, hasText: Bool)
    case pointer(CGPoint, active: Bool, tap: Bool, touch: Bool)
    case lifecycle(Phase)

    var type: String {
        switch self {
        case .state: "glow.state"
        case .voice: "glow.voice"
        case .typing: "glow.typing"
        case .pointer: "glow.pointer"
        case .lifecycle: "glow.lifecycle"
        }
    }

    var message: [String: Any] {
        var value: [String: Any] = ["type": self.type]
        switch self {
        case .state(let typing, let pill, let safe, let keyboard, let voice, let keys, let reduced):
            let r = pill ?? .zero
            value["mode"] = typing ? "typing" : "voice"
            value["pillRect"] = ["x": r.minX, "y": r.minY, "w": r.width, "h": r.height, "visible": pill != nil] as [String: Any]
            value["safeArea"] = ["top": safe.top, "bottom": safe.bottom, "left": safe.left, "right": safe.right]
            value["keyboardHeight"] = keyboard
            value["voiceBrightness"] = voice
            value["keyboardBrightness"] = keys
            value["reducedMotion"] = reduced
        case .voice(let level):
            value["level"] = min(1, max(0, level))
        case .typing(let edit, let caret, let zone, let hasText):
            value["event"] = edit.rawValue
            value["caret"] = ["x": caret?.midX ?? 0, "y": caret?.midY ?? 0, "valid": caret != nil] as [String: Any]
            value["zone"] = ["left": zone.minX, "right": zone.maxX, "top": zone.minY,
                             "bottom": zone.maxY, "hasText": hasText] as [String: Any]
        case .pointer(let point, let active, let tap, let touch):
            value["x"] = point.x
            value["y"] = point.y
            value["active"] = active
            value["tap"] = tap
            value["isTouch"] = touch
        case .lifecycle(let phase):
            value["phase"] = phase.rawValue
        }
        return value
    }
}

final class GlowStage: UIView {
    private var host: SolstoneTileHost?
    private var token = UUID()
    private var ready = false
    private var pending: [GlowSignal] = []
    private var deadline: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var delivery: Task<Void, Never>?
    private var bundle: GlowBundle?
    private var scene: GlowScene = .stars
    private var recovered = false
    private var dark = false
    private var state: GlowSignal?
    private var phase: GlowSignal = .lifecycle(.peeking)
    var onVisible: (() -> Void)?
    var onFailure: (() -> Void)?
    var onCover: (() -> Void)?

    func show(_ scene: GlowScene, bundle: GlowBundle) {
        self.recovered = false
        self.bundle = bundle
        self.scene = scene
        self.mount()
    }

    private func mount() {
        self.retire()
        self.onCover?()
        guard let bundle else { return }
        let package = self.scene == .stars ? bundle.stars : bundle.garden
        let scope = TileScope(owner: UUID(), pin: UUID(), manifestCID: package.manifestCID, grantGeneration: 1)
        let id = self.token
        do {
            let host = try SolstoneTileHost(
                package: package, scope: scope, store: nil,
                isAuthorized: { [weak self] in self?.token == id && $0 == scope },
                read: { [weak self] _, message in
                    guard let self, self.token == id else { throw TileHostError.unauthorized }
                    if message["type"] as? String == "glow.ready" {
                        guard !self.ready, message["id"] as? String == self.scene.rawValue,
                              message["v"] as? Int == 1, message["proto"] as? String == "solstone.glow"
                        else { throw TileHostError.unauthorized }
                        self.ready = true
                    }
                    return [:]
                }
            )
            self.host = host
            self.deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(7)) } catch { return }
                self?.failed(id)
            }
            host.onClosed = { [weak self] in
                guard let self, self.token == id else { return }
                self.close()
                self.onFailure?()
            }
            self.loading = Task { [weak self] in
                do {
                    guard let self else { return }
                    let web = try await host.open(frame: self.bounds)
                    guard self.token == id else { return }
                    web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    web.isUserInteractionEnabled = false
                    web.accessibilityElementsHidden = true
                    self.addSubview(web)
                    for _ in 0..<150 where !self.ready { try await Task.sleep(for: .milliseconds(25)) }
                    guard self.ready, self.token == id else { throw TileHostError.notReady }
                    if !bundle.words.isEmpty {
                        try await host.send(["type": "glow.dictionary", "words": bundle.words])
                    }
                    if let state = self.state { try await host.send(state.message) }
                    try await host.send(self.phase.message)
                    self.loading = nil
                    self.drain()
                    for _ in 0..<40 {
                        guard self.token == id else { return }
                        let config = WKSnapshotConfiguration()
                        config.afterScreenUpdates = true
                        config.snapshotWidth = 96
                        let image = try await web.takeSnapshot(configuration: config)
                        guard self.token == id else { return }
                        if Self.rendered(image, dark: self.dark) {
                            self.deadline?.cancel()
                            self.onVisible?()
                            return
                        }
                        try await Task.sleep(for: .milliseconds(40))
                    }
                    self.failed(id)
                } catch { self?.failed(id) }
            }
        } catch { self.failed(id) }
    }

    static func rendered(_ image: UIImage, dark: Bool) -> Bool {
        guard let cg = image.cgImage,
              let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        let samples = UnsafeBufferPointer(start: bytes, count: 4096)
        guard let low = samples.min(), let high = samples.max(), high - low >= 3 else { return false }
        return (samples.reduce(0) { $0 + Int($1) } < 128 * samples.count) == dark
    }

    func send(_ signal: GlowSignal) {
        switch signal {
        case .state(let typing, _, _, _, _, _, _):
            self.dark = typing
            self.state = signal
        case .lifecycle: self.phase = signal
        default: break
        }
        guard self.ready, self.loading == nil else { return }
        self.pending.removeAll { $0.type == signal.type }
        self.pending.append(signal)
        self.drain()
    }

    private func drain() {
        guard self.delivery == nil, let host else { return }
        let id = self.token
        self.delivery = Task { [weak self] in
            guard let self else { return }
            do {
                while !self.pending.isEmpty, self.token == id {
                    try await host.send(self.pending.removeFirst().message)
                    try await Task.sleep(for: .milliseconds(8))
                }
                if self.token == id { self.delivery = nil }
            } catch { self.failed(id) }
        }
    }

    private func failed(_ id: UUID) {
        guard self.token == id else { return }
        if self.recovered {
            self.close()
            self.onFailure?()
        } else {
            self.recovered = true
            self.mount()
        }
    }

    private func retire() {
        self.token = UUID()
        self.deadline?.cancel()
        self.loading?.cancel()
        self.loading = nil
        self.delivery?.cancel()
        self.delivery = nil
        self.pending.removeAll()
        self.ready = false
        self.host?.close()
        self.host = nil
    }

    func close() {
        self.retire()
        self.bundle = nil
        self.state = nil
        self.phase = .lifecycle(.peeking)
    }
}
