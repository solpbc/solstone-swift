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

/// Sealed host transport abstraction used to keep unit tests deterministic without
/// spawning `WKWebView` instances. Production always instantiates `SolstoneTileHost`.
@MainActor
protocol GlowStageTransport: AnyObject {
    var onClosed: (@MainActor () -> Void)? { get set }
    func open(frame: CGRect) async throws -> UIView
    func send(_ payload: [String: Any]) async throws
    func isRendered(dark: Bool) async throws -> Bool
    func close()
}

@MainActor
private final class TileHostStageTransport: GlowStageTransport {
    private let host: SolstoneTileHost
    private var webView: WKWebView?

    init(host: SolstoneTileHost) {
        self.host = host
    }

    var onClosed: (@MainActor () -> Void)? {
        get { self.host.onClosed }
        set { self.host.onClosed = newValue }
    }

    func open(frame: CGRect) async throws -> UIView {
        let web = try await self.host.open(frame: frame)
        self.webView = web
        return web
    }

    func send(_ payload: [String: Any]) async throws {
        try await self.host.send(payload)
    }

    func isRendered(dark: Bool) async throws -> Bool {
        guard let web = self.webView else { return false }
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        config.snapshotWidth = 96
        let image = try await web.takeSnapshot(configuration: config)
        return GlowStage.rendered(image, dark: dark)
    }

    func close() {
        self.webView = nil
        self.host.close()
    }
}

final class GlowStage: UIView {
    typealias TransportFactory = @MainActor (
        _ package: TilePackage,
        _ scope: TileScope,
        _ isAuthorized: @escaping @MainActor (TileScope) -> Bool,
        _ read: @escaping @MainActor (TileScope, [String: Any]) async throws -> [String: Any]
    ) throws -> any GlowStageTransport

    private enum Outgoing {
        case signal(GlowSignal, darkVersion: UInt64? = nil)
        case dictionary([String])

        var type: String {
            switch self {
            case .signal(let signal, _): signal.type
            case .dictionary: "glow.dictionary"
            }
        }

        var message: [String: Any] {
            switch self {
            case .signal(let signal, _): signal.message
            case .dictionary(let words): ["type": "glow.dictionary", "words": words]
            }
        }
    }

    private static let defaultTransportFactory: TransportFactory = { package, scope, isAuthorized, read in
        let host = try SolstoneTileHost(
            package: package, scope: scope, store: nil,
            isAuthorized: isAuthorized,
            read: read
        )
        return TileHostStageTransport(host: host)
    }

    private let makeTransport: TransportFactory
    private let readyPollInterval: Duration
    private let snapshotPollInterval: Duration
    private let deliveryInterval: Duration
    private let deadlineTimeout: Duration
    private var host: (any GlowStageTransport)?
    private weak var surfaceView: UIView?
    private var token = UUID()
    private var ready = false
    private var pending: [Outgoing] = []
    private var deadline: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var verifying: Task<Void, Never>?
    private var delivery: Task<Void, Never>?
    private var bundle: GlowBundle?
    private var scene: GlowScene = .stars
    private var recovered = false
    private var dark = false
    private var darkVersion: UInt64 = 0
    private var deliveredDarkVersion: UInt64?
    private var state: GlowSignal?
    private var stateVersion: UInt64 = 0
    private var phaseValue: GlowSignal.Phase = .quiesced
    private var phaseVersion: UInt64 = 0
    private var authorizedWords: [String]?
    private var dictionaryVersion: UInt64 = 0
    private(set) var isVisible = false
    var isMounted: Bool { self.host != nil }
    var isReady: Bool { self.ready }
    var currentScene: GlowScene { self.scene }
    var currentDark: Bool { self.dark }
    var currentPhase: GlowSignal.Phase { self.phaseValue }
    var onVisible: (() -> Void)?
    var onFailure: (() -> Void)?
    var onCover: (() -> Void)?

    init(
        frame: CGRect = .zero,
        makeTransport: TransportFactory? = nil,
        readyPollInterval: Duration = .milliseconds(25),
        snapshotPollInterval: Duration = .milliseconds(40),
        deliveryInterval: Duration = .milliseconds(8),
        deadlineTimeout: Duration = .seconds(7)
    ) {
        self.makeTransport = makeTransport ?? Self.defaultTransportFactory
        self.readyPollInterval = readyPollInterval
        self.snapshotPollInterval = snapshotPollInterval
        self.deliveryInterval = deliveryInterval
        self.deadlineTimeout = deadlineTimeout
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ scene: GlowScene, bundle: GlowBundle) {
        self.recovered = false
        self.authorizedWords = nil
        self.dictionaryVersion &+= 1
        self.bundle = bundle
        self.scene = scene
        self.mount()
    }

    /// Sends owner words only after the caller has acquired session isolation and verified the bundle.
    /// Queues automatically when the stage is still loading.
    func sendDictionary(_ words: [String]) {
        guard !words.isEmpty else { return }
        self.authorizedWords = words
        self.dictionaryVersion &+= 1
        guard self.ready, self.loading == nil else { return }
        self.enqueue(.dictionary(words))
        self.drain()
    }

    /// Covers a currently visible stage behind the solid fallback ground and waits until
    /// a frame matching the latest `currentDark` renders before firing `onVisible` again.
    func hideUntilRendered() {
        guard self.isVisible, self.loading == nil, let host = self.host else { return }
        self.isVisible = false
        self.onCover?()
        self.startVerification(id: self.token, host: host)
    }

    private func mount() {
        self.retire()
        self.onCover?()
        guard let bundle else { return }
        let package = self.scene == .stars ? bundle.stars : bundle.garden
        let scope = TileScope(owner: UUID(), pin: UUID(), manifestCID: package.manifestCID, grantGeneration: 1)
        let id = self.token
        do {
            let host = try self.makeTransport(
                package,
                scope,
                { [weak self] in self?.token == id && $0 == scope },
                { [weak self] _, message in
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
            self.armDeadline(id: id)
            host.onClosed = { [weak self] in
                guard let self, self.token == id else { return }
                self.close()
                self.onFailure?()
            }
            self.loading = Task { [weak self] in
                do {
                    guard let self else { return }
                    let surface = try await host.open(frame: self.bounds)
                    guard self.token == id else { return }
                    surface.frame = self.bounds
                    surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    surface.isUserInteractionEnabled = false
                    surface.accessibilityElementsHidden = true
                    self.surfaceView = surface
                    self.addSubview(surface)
                    for _ in 0..<150 where !self.ready { try await Task.sleep(for: self.readyPollInterval) }
                    guard self.ready, self.token == id else { throw TileHostError.notReady }

                    let dictVersion = self.dictionaryVersion
                    if let words = self.authorizedWords, !words.isEmpty {
                        try await host.send(["type": "glow.dictionary", "words": words])
                        guard self.token == id else { return }
                    }
                    let stateVersion = self.stateVersion
                    let sentDarkVersion = self.darkVersion
                    if let state = self.state {
                        try await host.send(state.message)
                        guard self.token == id else { return }
                    }
                    self.deliveredDarkVersion = sentDarkVersion
                    let phaseVersion = self.phaseVersion
                    try await host.send(GlowSignal.lifecycle(self.phaseValue).message)
                    guard self.token == id else { return }

                    self.loading = nil
                    // Flush any updates that arrived across the initial send suspensions.
                    if self.dictionaryVersion != dictVersion, let words = self.authorizedWords, !words.isEmpty {
                        self.enqueue(.dictionary(words))
                    }
                    if self.stateVersion != stateVersion, let state = self.state {
                        self.enqueue(.signal(state, darkVersion: self.darkVersion))
                    }
                    if self.phaseVersion != phaseVersion {
                        self.enqueue(.signal(.lifecycle(self.phaseValue)))
                    }
                    self.drain()
                    self.startVerification(id: id, host: host)
                } catch { self?.failed(id) }
            }
        } catch { self.failed(id) }
    }

    private func armDeadline(id: UUID) {
        self.deadline?.cancel()
        let timeout = self.deadlineTimeout
        self.deadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.failed(id)
        }
    }

    private func startVerification(id: UUID, host: any GlowStageTransport) {
        self.verifying?.cancel()
        self.armDeadline(id: id)
        let pollInterval = self.snapshotPollInterval
        self.verifying = Task { [weak self] in
            do {
                guard let self else { return }
                var attempts = 0
                while attempts < 40 {
                    while self.deliveredDarkVersion != self.darkVersion, self.token == id {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    guard self.token == id, !Task.isCancelled else { return }
                    let expectedDarkVersion = self.darkVersion
                    let expectedDark = self.dark
                    let rendered = try await host.isRendered(dark: expectedDark)
                    guard self.token == id, !Task.isCancelled else { return }
                    if self.darkVersion != expectedDarkVersion || self.dark != expectedDark {
                        continue
                    }
                    if rendered && self.deliveredDarkVersion == expectedDarkVersion {
                        self.deadline?.cancel()
                        self.deadline = nil
                        self.verifying = nil
                        self.isVisible = true
                        self.onVisible?()
                        return
                    }
                    attempts += 1
                    try await Task.sleep(for: pollInterval)
                }
                guard !Task.isCancelled else { return }
                self.failed(id)
            } catch {
                guard !Task.isCancelled else { return }
                self?.failed(id)
            }
        }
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
        var darkChanged = false
        var signalDarkVersion: UInt64?
        switch signal {
        case .state(let typing, _, _, _, _, _, _):
            darkChanged = (self.dark != typing)
            if darkChanged {
                self.dark = typing
                self.darkVersion &+= 1
            }
            self.state = signal
            self.stateVersion &+= 1
            signalDarkVersion = self.darkVersion
        case .lifecycle(let phase):
            self.phaseValue = phase
            self.phaseVersion &+= 1
        default: break
        }
        guard self.ready, self.loading == nil else { return }
        self.enqueue(.signal(signal, darkVersion: signalDarkVersion))
        self.drain()
        if darkChanged, self.verifying != nil, let host = self.host {
            self.startVerification(id: self.token, host: host)
        }
    }

    private func enqueue(_ item: Outgoing) {
        self.pending.removeAll { $0.type == item.type }
        self.pending.append(item)
    }

    private func drain() {
        guard self.delivery == nil, let host else { return }
        let id = self.token
        let interval = self.deliveryInterval
        self.delivery = Task { [weak self] in
            guard let self else { return }
            do {
                while !self.pending.isEmpty, self.token == id {
                    let next = self.pending.removeFirst()
                    try await host.send(next.message)
                    guard self.token == id else { return }
                    if case .signal(_, let darkVersion?) = next {
                        self.deliveredDarkVersion = darkVersion
                    }
                    if !self.pending.isEmpty, self.token == id {
                        try await Task.sleep(for: interval)
                    }
                }
                if self.token == id { self.delivery = nil }
            } catch {
                guard !Task.isCancelled else { return }
                self.failed(id)
            }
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
        self.deadline = nil
        self.loading?.cancel()
        self.loading = nil
        self.verifying?.cancel()
        self.verifying = nil
        self.delivery?.cancel()
        self.delivery = nil
        self.pending.removeAll()
        self.ready = false
        self.isVisible = false
        self.deliveredDarkVersion = nil
        self.host?.onClosed = nil
        self.host?.close()
        self.host = nil
        self.surfaceView?.removeFromSuperview()
        self.surfaceView = nil
    }

    func close() {
        self.retire()
        self.bundle = nil
        self.authorizedWords = nil
        self.dictionaryVersion &+= 1
        self.state = nil
        self.stateVersion &+= 1
        self.phaseValue = .quiesced
        self.phaseVersion &+= 1
    }
}
