// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import SolstoneSmile
import SwiftUI
import UIKit

nonisolated struct WatchGlowVoiceSignal: Equatable, Sendable {
    let paper: Bool
    let level: Double
    let onsetSeq: Int

    static let silentNight = WatchGlowVoiceSignal(paper: false, level: 0, onsetSeq: 0)
}

/// Non-observable hot signal box updated on audio meter callbacks and read inside the 30 Hz
/// SMILe `Canvas`, avoiding redundant SwiftUI view invalidations while keeping 30 Hz pacing
/// independent of CoreAudio's ~100 ms watchOS input tap cadence.
@MainActor
final class WatchGlowLiveSignal {
    var value: WatchGlowVoiceSignal = .silentNight
}

nonisolated struct WatchGlowTapWave: Equatable, Sendable {
    let origin: CGPoint
    let startMonotonic: TimeInterval
}

nonisolated enum WatchSmileNoteLayout {
    /// Checks whether a tapped note fits comfortably on one line inside SMILe's
    /// `<text id="note" font-size="11.5">` box at the current watch size.
    static func fitsInSMILe(_ note: String, size: CGSize) -> Bool {
        guard size.width > 20, size.height > 20 else { return true }
        let scale = max(size.width, size.height) / 200.0
        let ptSize = 11.5 * scale
        let base = UIFont.systemFont(ofSize: ptSize, weight: .regular)
        let desc = base.fontDescriptor
            .withDesign(.serif)?
            .withSymbolicTraits(.traitItalic) ?? base.fontDescriptor
        let font = UIFont(descriptor: desc, size: ptSize)
        let width = (note as NSString).size(withAttributes: [.font: font]).width
        return width <= size.width - 14
    }
}

nonisolated struct WatchSmileCrestCurve: Equatable, Sendable {
    let durationMs: Double
    let start: Double
    let end: Double
    let ax: Double
    let ay: Double
    let bx: Double
    let by: Double
    let offset: Double

    func radius(atAge age: Double) -> Double {
        let eased = Self.ease(age, ax: self.ax, ay: self.ay, bx: self.bx, by: self.by)
        return (self.start + (self.end - self.start) * eased) * self.offset
    }

    static func ease(_ t: Double, ax: Double, ay: Double, bx: Double, by: Double) -> Double {
        let clamped = min(1, max(0, t))
        func curve(_ u: Double, _ a: Double, _ b: Double) -> Double {
            let v = 1 - u
            return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u
        }
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<18 {
            let mid = (lo + hi) * 0.5
            if curve(mid, ax, bx) < clamped { lo = mid } else { hi = mid }
        }
        return curve((lo + hi) * 0.5, ay, by)
    }
}

nonisolated struct WatchSmileSwitchCommand: Equatable, Sendable {
    let id: String
    let property: Player.Property
    let value: Float
}

nonisolated struct WatchSmileAssetError: Error, Sendable {
    let reason: String
}

nonisolated struct WatchSmileSceneAsset: Sendable {
    nonisolated struct StarPoint: Decodable, Equatable, Sendable {
        let id: String
        let x: Double
        let y: Double
        let r: Double
    }
    nonisolated struct StarAnchor: Decodable, Equatable, Sendable {
        let id: String
        let x: Double
        let y: Double
    }
    nonisolated struct GardenAnchor: Decodable, Equatable, Sendable {
        let plant: String
        let x: Double
        let y: Double
        let head: [Double]
    }
    private nonisolated struct PalettesFile: Decodable {
        nonisolated struct Stars: Decodable {
            let stars: [StarPoint]
            let anchors: [StarAnchor]
        }
        nonisolated struct Garden: Decodable {
            let anchors: [GardenAnchor]
        }
        let stars: Stars
        let garden: Garden
    }

    let scene: WatchGlowScene
    let svgData: Data
    let voiceCrest: WatchSmileCrestCurve
    let tapCrest: WatchSmileCrestCurve
    let toPaper: [WatchSmileSwitchCommand]
    let toNight: [WatchSmileSwitchCommand]
    let baseStars: [StarPoint]
    let starAnchors: [StarAnchor]
    let gardenAnchors: [GardenAnchor]

    /// Author-default ground right after `Player.init` or `Player.reset()`.
    /// Stars starts in night (`false`), Garden starts in paper (`true`).
    var defaultIsPaper: Bool { self.scene == .garden }

    static func load(_ scene: WatchGlowScene) throws -> WatchSmileSceneAsset {
        let name = scene.rawValue
        guard let svgURL = WatchGlowArtBundle.resourceURL(name: name, ext: "svg"),
              let palettesURL = WatchGlowArtBundle.resourceURL(name: "palettes", ext: "json"),
              let paperURL = WatchGlowArtBundle.resourceURL(name: "\(name)-to-paper", ext: "txt"),
              let nightURL = WatchGlowArtBundle.resourceURL(name: "\(name)-to-night", ext: "txt")
        else {
            throw WatchSmileAssetError(reason: "Missing bundled Watch Glow art for \(name)")
        }
        let svgData = try Data(contentsOf: svgURL)
        let palettes = try JSONDecoder().decode(PalettesFile.self, from: Data(contentsOf: palettesURL))
        let parsed = WatchSmileSVGInspector.parse(svgData)
        let paperRaw = try String(contentsOf: paperURL, encoding: .utf8)
        let nightRaw = try String(contentsOf: nightURL, encoding: .utf8)
        let toPaper = Self.compressSwitch(paperRaw, gradients: parsed.gradients)
        let toNight = Self.compressSwitch(nightRaw, gradients: parsed.gradients)
        return WatchSmileSceneAsset(
            scene: scene,
            svgData: svgData,
            voiceCrest: parsed.crest(tap: false),
            tapCrest: parsed.crest(tap: true),
            toPaper: toPaper,
            toNight: toNight,
            baseStars: palettes.stars.stars,
            starAnchors: palettes.stars.anchors,
            gardenAnchors: palettes.garden.anchors
        )
    }

    /// Collapses uniform gradient stop recolours into a single gradient-level Fill command.
    static func compressSwitch(_ text: String, gradients: [(id: String, stopIDs: [String?])]) -> [WatchSmileSwitchCommand] {
        var colors: [String: Float] = [:]
        var colorOrder: [String] = []
        var others: [WatchSmileSwitchCommand] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: " ")
            guard parts.count >= 4,
                  let propRaw = Int32(parts[2]),
                  let prop = Player.Property(rawValue: propRaw),
                  let val = Float(parts[3])
            else { continue }
            let id = String(parts[1])
            if prop == .fill {
                if colors[id] == nil { colorOrder.append(id) }
                colors[id] = val
            } else {
                others.append(WatchSmileSwitchCommand(id: id, property: prop, value: val))
            }
        }
        var out: [WatchSmileSwitchCommand] = []
        for grad in gradients {
            guard !grad.stopIDs.isEmpty else { continue }
            var values: [Float] = []
            values.reserveCapacity(grad.stopIDs.count)
            var allNamedAndPresent = true
            for sid in grad.stopIDs {
                guard let sid, let v = colors[sid] else {
                    allNamedAndPresent = false
                    break
                }
                values.append(v)
            }
            if allNamedAndPresent, let first = values.first, values.allSatisfy({ $0 == first }) {
                out.append(WatchSmileSwitchCommand(id: grad.id, property: .fill, value: first))
                for sid in grad.stopIDs {
                    if let sid { colors.removeValue(forKey: sid) }
                }
            }
        }
        for id in colorOrder {
            if let v = colors[id] {
                out.append(WatchSmileSwitchCommand(id: id, property: .fill, value: v))
            }
        }
        out.append(contentsOf: others)
        return out
    }
}

private nonisolated final class WatchSmileSVGInspector: NSObject, XMLParserDelegate {
    struct AnimateInfo {
        var durMs: Double = 1400
        var start: Double = 2
        var end: Double = 62
        var splines: [Double] = [0.25, 0.55, 0.45, 1]
    }
    var animates: [String: AnimateInfo] = [:]
    var stopOffsets: [String: Double] = [:]
    var gradients: [(id: String, stopIDs: [String?])] = []
    private var currentGradID: String?
    private var currentStops: [String?] = []

    static func parse(_ data: Data) -> WatchSmileSVGInspector {
        let inspector = WatchSmileSVGInspector()
        let parser = XMLParser(data: data)
        parser.delegate = inspector
        parser.parse()
        return inspector
    }

    func crest(tap: Bool) -> WatchSmileCrestCurve {
        let key = tap ? "tapA" : "voiceA"
        let fallback = tap
            ? AnimateInfo(durMs: 1400, start: 2, end: 62, splines: [0.25, 0.55, 0.45, 1])
            : AnimateInfo(durMs: 1900, start: 4, end: 150, splines: [0.2, 0.6, 0.4, 1])
        let info = self.animates[key] ?? fallback
        let offset = self.stopOffsets[tap ? "wt2" : "wv1"] ?? (tap ? 0.965 : 0.9)
        return WatchSmileCrestCurve(
            durationMs: info.durMs,
            start: info.start,
            end: info.end,
            ax: info.splines[0],
            ay: info.splines[1],
            bx: info.splines[2],
            by: info.splines[3],
            offset: offset
        )
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "linearGradient" || elementName == "radialGradient" {
            self.currentGradID = attributeDict["id"]
            self.currentStops = []
        } else if elementName == "stop" {
            let sid = attributeDict["id"]
            if self.currentGradID != nil { self.currentStops.append(sid) }
            if let sid, let offStr = attributeDict["offset"], let off = Double(offStr) {
                self.stopOffsets[sid] = off
            }
        } else if elementName == "animate", let id = attributeDict["id"],
                  id == "voiceA" || id == "tapA" {
            var info = AnimateInfo()
            if let dur = attributeDict["dur"]?.replacingOccurrences(of: "s", with: ""),
               let sec = Double(dur) {
                info.durMs = sec * 1000
            }
            if let vals = attributeDict["values"]?.split(separator: ";"), vals.count >= 2,
               let s = Double(vals[0]), let e = Double(vals[1]) {
                info.start = s
                info.end = e
            }
            if let ks = attributeDict["keySplines"]?.split(separator: " ").compactMap({ Double($0) }),
               ks.count >= 4 {
                info.splines = Array(ks.prefix(4))
            }
            self.animates[id] = info
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "linearGradient" || elementName == "radialGradient" {
            if let id = self.currentGradID {
                self.gradients.append((id: id, stopIDs: self.currentStops))
            }
            self.currentGradID = nil
            self.currentStops = []
        }
    }
}

nonisolated struct WatchSmileEmittedInput: Equatable, Sendable {
    let at: Int64
    let id: String
    let property: Player.Property
    let value: Float
}

nonisolated struct WatchSmilePerfSnapshot: Codable, Equatable, Sendable {
    let scene: String
    let width: Double
    let height: Double
    let frames: Int
    let elapsedMs: Int64
    let drawP50Ms: Double
    let drawP95Ms: Double
    let drawP99Ms: Double
    let drawMaxMs: Double
    let intervalP50Ms: Double
    let intervalP95Ms: Double
    let intervalMaxMs: Double
    let errorCount: Int
    let maxBatchCount: Int
}

@MainActor
final class WatchSmileGlowController {
    private static let logger = Logger(subsystem: "app.solstone.swift", category: "watch-glow-smile")
    static let maxQueuePerDraw = 64
    static let voiceTags = ["A", "B", "C", "D", "E"]
    static let gardenBaseX: [Double] = [36, 68, 101, 133, 165]

    private struct ActiveWave {
        let startMs: Int64
        let x: Double
        let y: Double
        let isTap: Bool
        let strength: Double
        let slot: Int
    }

    private struct LightPoint {
        let id: String
        var x: Double
        var y: Double
        let base: Float
    }

    let asset: WatchSmileSceneAsset
    let player: Player
    private let rng: () -> Double
    private let wordsProvider: () -> [String]
    private let monotonicSeconds: () -> Double

    private(set) var currentGroundIsPaper: Bool
    private(set) var seeded = false
    private(set) var seedAngle: Double = 0
    private(set) var gardenSeed: [(scale: Double, dx: Double)] = []
    private(set) var lastDocMs: Int64 = 0
    private(set) var lastTickDate = Date.distantPast
    private(set) var errorCount = 0
    private(set) var maxBatchObserved = 0
    private(set) var lastFrameInputs: [WatchSmileEmittedInput] = []
    private(set) var lastTextSet: [(id: String, value: String)] = []

    private var activeBegan: Date?
    private var originMonotonic: TimeInterval?
    private var lastStepMonotonic: TimeInterval?
    private var voiceEnv: Double = 0
    private var peakEnv: Double = 0
    private var prevPeakEnv: Double = 0
    private var lastVoiceWaveMs: Int64 = -10_000
    private var appliedVoiceOpacity: Float = 0.22
    private var wasPaper: Bool
    private var wasChoosing = false
    private var needsSeedReplay = false

    private var points: [LightPoint] = []
    private var appliedValues: [Float] = []
    private var anchors: [CGPoint] = []
    private var activeWaves: [ActiveWave] = []
    private var voiceSlot = 0
    private var tapSlot = 0
    private var lastVoiceOnsetSeq = 0
    private var lastTapWaveStart: TimeInterval = -1
    private var lastNoteSeq = 0
    private var lastAnchorIndex = -1
    private var nextWordMs: Int64 = 1400
    private var wordDeck: [String] = []
    private var needsResync = false

    #if DEBUG
    private var perfDrawSeconds: [Double] = []
    private var perfIntervalSeconds: [Double] = []
    private var perfLastDrawStart: Double?
    private var perfFirstDrawMs: Int64?
    var collectPerf = false
    #endif

    init(
        scene: WatchGlowScene,
        wordsProvider: @escaping () -> [String] = { [] },
        rng: @escaping () -> Double = { Double.random(in: 0..<1) },
        monotonicSeconds: @escaping () -> Double = WatchCaptureMonotonicClock.seconds
    ) throws {
        let loaded = try WatchSmileSceneAsset.load(scene)
        let player = try Player(loaded.svgData, mode: .strict)
        self.asset = loaded
        self.player = player
        self.wordsProvider = wordsProvider
        self.rng = rng
        self.monotonicSeconds = monotonicSeconds
        self.currentGroundIsPaper = loaded.defaultIsPaper
        self.wasPaper = loaded.defaultIsPaper
        self.resetPointsToBase()
    }

    nonisolated static func mapPoint(_ point: CGPoint, in size: CGSize) -> CGPoint {
        let scale = max(size.width, size.height) / 200.0
        guard scale > 0 else { return CGPoint(x: 100, y: 100) }
        let tx = (size.width - 200.0 * scale) / 2.0
        let ty = (size.height - 200.0 * scale) / 2.0
        return CGPoint(x: (point.x - tx) / scale, y: (point.y - ty) / scale)
    }

    private func resetPointsToBase() {
        if self.asset.scene == .stars {
            self.points = self.asset.baseStars.map { LightPoint(id: $0.id, x: $0.x, y: $0.y, base: Float($0.r)) }
            self.appliedValues = self.asset.baseStars.map { Float($0.r) }
            self.anchors = self.asset.starAnchors.map { CGPoint(x: $0.x, y: $0.y) }
        } else {
            self.points = self.asset.gardenAnchors.enumerated().map { idx, a in
                LightPoint(id: "f\(idx + 1)", x: a.head[0], y: a.head[1], base: 0)
            }
            self.appliedValues = Array(repeating: 0, count: self.asset.gardenAnchors.count)
            self.anchors = self.asset.gardenAnchors.map { CGPoint(x: $0.head[0], y: $0.head[1]) }
        }
    }

    func resetForNewGlow(began: Date) {
        self.player.reset()
        self.activeBegan = began
        self.originMonotonic = nil
        self.lastStepMonotonic = nil
        self.lastDocMs = 0
        self.currentGroundIsPaper = self.asset.defaultIsPaper
        self.wasPaper = self.asset.defaultIsPaper
        self.seeded = false
        self.needsSeedReplay = false
        self.voiceEnv = 0
        self.peakEnv = 0
        self.prevPeakEnv = 0
        self.lastVoiceWaveMs = -10_000
        self.appliedVoiceOpacity = 0.22
        self.wasChoosing = false
        self.activeWaves.removeAll(keepingCapacity: true)
        self.voiceSlot = 0
        self.tapSlot = 0
        self.lastVoiceOnsetSeq = 0
        self.lastTapWaveStart = -1
        self.nextWordMs = 1400
        self.wordDeck = []
        self.needsResync = false
        self.resetPointsToBase()
    }

    private func nextWord() -> String? {
        if self.wordDeck.isEmpty {
            var pool = self.wordsProvider()
            guard !pool.isEmpty else { return nil }
            for i in stride(from: pool.count - 1, through: 1, by: -1) {
                let j = min(i, Int(self.rng() * Double(i + 1)))
                pool.swapAt(i, j)
            }
            self.wordDeck = pool
        }
        return self.wordDeck.popLast()
    }

    private func generateSeedCommands() -> [WatchSmileSwitchCommand] {
        var cmds: [WatchSmileSwitchCommand] = []
        if self.asset.scene == .stars {
            let angle = (self.rng() * 360.0).rounded()
            self.seedAngle = angle
            cmds.append(WatchSmileSwitchCommand(id: "sky", property: .rotate, value: Float(angle)))
            let rad = angle * .pi / 180.0
            let c = cos(rad), s = sin(rad)
            func rot(_ x: Double, _ y: Double) -> (Double, Double) {
                let dx = x - 100.0, dy = y - 100.0
                return (100.0 + dx * c - dy * s, 100.0 + dx * s + dy * c)
            }
            self.points = self.asset.baseStars.map { p in
                let (rx, ry) = rot(p.x, p.y)
                return LightPoint(id: p.id, x: rx, y: ry, base: Float(p.r))
            }
            self.appliedValues = self.asset.baseStars.map { Float($0.r) }
            self.anchors = self.asset.starAnchors.map { a in
                let (rx, ry) = rot(a.x, a.y)
                return CGPoint(x: rx, y: ry)
            }
        } else {
            var layout: [(Double, Double)] = []
            var newPoints: [LightPoint] = []
            var newAnchors: [CGPoint] = []
            for (idx, anchor) in self.asset.gardenAnchors.enumerated() {
                let baseX = Self.gardenBaseX[min(idx, Self.gardenBaseX.count - 1)]
                let k = 0.88 + self.rng() * (1.15 - 0.88)
                let dx = -6.0 + self.rng() * 12.0
                layout.append((k, dx))
                cmds.append(WatchSmileSwitchCommand(id: anchor.plant, property: .scaleLocal, value: Float(k)))
                cmds.append(WatchSmileSwitchCommand(id: anchor.plant, property: .translateX, value: Float(baseX + dx)))
                let hx = baseX + dx + (anchor.head[0] - baseX) * k
                let hy = 204.0 + (anchor.head[1] - 204.0) * k
                newPoints.append(LightPoint(id: "f\(idx + 1)", x: hx, y: hy, base: 0))
                newAnchors.append(CGPoint(x: hx, y: hy))
            }
            self.gardenSeed = layout
            self.points = newPoints
            self.appliedValues = Array(repeating: 0, count: newPoints.count)
            self.anchors = newAnchors
        }
        return cmds
    }

    private func replayCurrentSeedCommands() -> [WatchSmileSwitchCommand] {
        var cmds: [WatchSmileSwitchCommand] = []
        if self.asset.scene == .stars {
            cmds.append(WatchSmileSwitchCommand(id: "sky", property: .rotate, value: Float(self.seedAngle)))
        } else {
            for (idx, anchor) in self.asset.gardenAnchors.enumerated() where idx < self.gardenSeed.count {
                let baseX = Self.gardenBaseX[min(idx, Self.gardenBaseX.count - 1)]
                let (k, dx) = self.gardenSeed[idx]
                cmds.append(WatchSmileSwitchCommand(id: anchor.plant, property: .scaleLocal, value: Float(k)))
                cmds.append(WatchSmileSwitchCommand(id: anchor.plant, property: .translateX, value: Float(baseX + dx)))
            }
        }
        return cmds
    }

    private func pickWordAnchor() -> CGPoint {
        guard !self.anchors.isEmpty else { return CGPoint(x: 100, y: 92) }
        let safeIndices = self.anchors.indices.filter { idx in
            let p = self.anchors[idx]
            let wy = p.y - (self.asset.scene == .stars ? 15.0 : 22.0)
            return wy >= 52 && wy <= 165 && p.x >= 44 && p.x <= 156
        }
        let pool = safeIndices.isEmpty ? Array(self.anchors.indices) : safeIndices
        let filtered = pool.count > 1 ? pool.filter { $0 != self.lastAnchorIndex } : pool
        let chosen = filtered[min(filtered.count - 1, Int(self.rng() * Double(filtered.count)))]
        self.lastAnchorIndex = chosen
        return self.anchors[chosen]
    }

    @discardableResult
    func draw(
        in context: GraphicsContext,
        size: CGSize,
        now: TimeInterval,
        tickDate: Date = Date(),
        input: WatchGlowVoiceSignal,
        taps: [WatchGlowTapWave],
        choosing: Bool,
        previewPaper: Bool,
        note: String?,
        noteSeq: Int,
        noteUsesSMILe: Bool,
        began: Date,
        running: Bool,
        reduced: Bool
    ) -> Int64 {
        self.lastTickDate = tickDate
        guard size.width > 0, size.height > 0 else { return 0 }

        if self.activeBegan != began {
            self.resetForNewGlow(began: began)
            self.lastNoteSeq = noteSeq
        }

        if self.needsResync {
            self.player.reset()
            self.currentGroundIsPaper = self.asset.defaultIsPaper
            self.appliedValues = self.points.map(\.base)
            self.appliedVoiceOpacity = 0.22
            self.lastDocMs = 0
            self.originMonotonic = now
            self.needsSeedReplay = self.seeded
            self.needsResync = false
        }

        if running && self.originMonotonic == nil {
            self.originMonotonic = now
        }

        let dt = max(0, min(0.25, now - (self.lastStepMonotonic ?? now)))
        self.lastStepMonotonic = now

        let docMs: Int64
        if !running || reduced {
            docMs = self.lastDocMs
        } else {
            let elapsed = Int64(max(0, (now - (self.originMonotonic ?? now)) * 1000.0))
            docMs = max(self.lastDocMs, elapsed)
        }
        self.lastDocMs = docMs

        var queued = 0
        self.lastFrameInputs.removeAll(keepingCapacity: true)
        self.lastTextSet.removeAll(keepingCapacity: true)

        func flushScratchIfFull() {
            guard queued >= Self.maxQueuePerDraw else { return }
            self.maxBatchObserved = max(self.maxBatchObserved, queued)
            var scratch = context
            scratch.clip(to: Path())
            do {
                _ = try self.player.draw(scratch, docMs, size)
            } catch {
                self.recordError(error, stage: "scratch-draw")
            }
            queued = 0
        }

        func emit(_ id: String, _ prop: Player.Property, _ value: Float = 0) {
            flushScratchIfFull()
            do {
                try self.player.input(docMs, id, prop, value)
                queued += 1
                self.lastFrameInputs.append(WatchSmileEmittedInput(at: docMs, id: id, property: prop, value: value))
            } catch {
                self.recordError(error, stage: "input(\(id),\(prop.rawValue))")
            }
        }

        func setText(_ id: String, _ value: String) {
            do {
                try self.player.setText(id, value)
                self.lastTextSet.append((id: id, value: value))
            } catch {
                self.recordError(error, stage: "setText(\(id))")
            }
        }

        // 1. Seed once per glow (or replay current seed after error resync).
        if !self.seeded {
            for cmd in self.generateSeedCommands() { emit(cmd.id, cmd.property, cmd.value) }
            self.seeded = true
        } else if self.needsSeedReplay {
            for cmd in self.replayCurrentSeedCommands() { emit(cmd.id, cmd.property, cmd.value) }
            self.needsSeedReplay = false
        }

        // 2. Ground switch (voice = paper, tap mode or guide/no-mic = night).
        let wantPaper = !choosing && (previewPaper || input.paper)
        if wantPaper != self.currentGroundIsPaper {
            let cmds = wantPaper ? self.asset.toPaper : self.asset.toNight
            for cmd in cmds { emit(cmd.id, cmd.property, cmd.value) }
            self.currentGroundIsPaper = wantPaper
        }

        // 3. Mode transition cleanup (fires once per real transition).
        let enteringNightOrTap = (choosing && !self.wasChoosing) || (!wantPaper && self.wasPaper)
        let leavingTap = !choosing && self.wasChoosing
        if enteringNightOrTap {
            for tag in Self.voiceTags {
                emit("voice\(tag)", .end, 0)
            }
            emit("wordIn", .end, 0)
            self.activeWaves.removeAll { !$0.isTap }
            self.voiceEnv = 0
            self.peakEnv = 0
            self.prevPeakEnv = 0
            self.lastVoiceWaveMs = -10_000
            if self.appliedVoiceOpacity != 0.22 {
                emit("voice", .opacity, 0.22)
                self.appliedVoiceOpacity = 0.22
            }
        }
        if leavingTap {
            emit("noteIn", .end, 0)
            emit("tapA", .end, 0)
            emit("tapB", .end, 0)
            emit("tapC", .end, 0)
            self.activeWaves.removeAll { $0.isTap }
            self.nextWordMs = max(self.nextWordMs, docMs + 1400)
        }
        self.wasPaper = wantPaper
        self.wasChoosing = choosing

        // 4. Voice level envelope (120 ms attack, 400 ms decay; held at 0.22 in tap mode).
        let goal = (wantPaper && !choosing) ? min(1, max(0, input.level)) : 0
        let tau = goal > self.voiceEnv ? 0.120 : 0.400
        if dt > 0 {
            self.voiceEnv += (goal - self.voiceEnv) * (1.0 - exp(-dt / tau))
        } else if goal == 0 {
            self.voiceEnv = 0
        }
        if self.voiceEnv < 0.003 && goal == 0 { self.voiceEnv = 0 }
        let voiceScale = reduced ? 0.35 : 0.70
        let targetVoiceOpacity = Float((0.22 + voiceScale * self.voiceEnv) * 1000).rounded() / 1000
        if (targetVoiceOpacity == 0.22 && self.appliedVoiceOpacity != 0.22)
            || abs(targetVoiceOpacity - self.appliedVoiceOpacity) >= 0.004 {
            emit("voice", .opacity, targetVoiceOpacity)
            self.appliedVoiceOpacity = targetVoiceOpacity
        }

        // 5. Voice waves (vA..vE in vAg..vEg): rising-peak + sustained triggers.
        let hardOnset = input.onsetSeq > self.lastVoiceOnsetSeq
        if hardOnset { self.lastVoiceOnsetSeq = input.onsetSeq }
        if wantPaper && !choosing {
            let pTau = goal > self.peakEnv ? 0.045 : 0.240
            if dt > 0 {
                self.peakEnv += (goal - self.peakEnv) * (1.0 - exp(-dt / pTau))
            } else if goal > 0 {
                self.peakEnv = max(self.peakEnv, goal * 0.59)
            } else {
                self.peakEnv = 0
            }
            let sinceLastMs = docMs - self.lastVoiceWaveMs
            let rising = self.peakEnv > 0.22 && (self.peakEnv - self.prevPeakEnv) > 0.012 && sinceLastMs >= 420
            let sustained = self.peakEnv > 0.18 && sinceLastMs >= 800
            let onset = hardOnset && sinceLastMs >= 420
            if !reduced && (onset || rising || sustained) {
                self.lastVoiceWaveMs = docMs
                let strength = min(1.0, max(0.45, max(self.peakEnv, goal * 0.72) * 1.15))
                let slot = self.voiceSlot % Self.voiceTags.count
                self.voiceSlot += 1
                let tag = Self.voiceTags[slot]
                emit("v\(tag)", .x, 100)
                emit("v\(tag)", .y, 100)
                emit("v\(tag)g", .opacity, Float((strength * 100.0).rounded() / 100.0))
                emit("voice\(tag)", .begin, 0)
                self.activeWaves.append(ActiveWave(
                    startMs: docMs, x: 100, y: 100, isTap: false,
                    strength: strength, slot: slot
                ))
            }
            self.prevPeakEnv = self.peakEnv
        } else {
            self.peakEnv = 0
            self.prevPeakEnv = 0
        }

        // 6. Tap waves (strictly one origin per tap, inverse-mapped into SVG viewBox).
        for tap in taps where tap.startMonotonic > self.lastTapWaveStart {
            self.lastTapWaveStart = tap.startMonotonic
            let mapped = Self.mapPoint(tap.origin, in: size)
            let vx = Float(mapped.x)
            let vy = Float(mapped.y)
            guard !reduced else { continue }
            let slot = self.tapSlot % 3
            self.tapSlot += 1
            let tag = ["A", "B", "C"][slot]
            emit("t\(tag)", .x, vx)
            emit("t\(tag)", .y, vy)
            emit("tap\(tag)", .begin, 0)
            self.activeWaves.append(ActiveWave(
                startMs: docMs, x: Double(vx), y: Double(vy),
                isTap: true, strength: 1.0, slot: slot
            ))
        }

        // 7. Tapped note (`note` / `noteIn`).
        if noteSeq > self.lastNoteSeq {
            self.lastNoteSeq = noteSeq
            if let note, !note.isEmpty, noteUsesSMILe && !reduced {
                setText("note", note)
                emit("noteIn", .begin, 0)
            }
        }

        // 8. Live owner glow words (one at a time every 8.5–9.5 s in voice mode; 0 on night or when store empty).
        if running && wantPaper && !choosing && !reduced && docMs >= self.nextWordMs {
            if let word = self.nextWord() {
                let anchor = self.pickWordAnchor()
                let wx = Float(min(147.0, max(53.0, anchor.x)))
                let wyOffset = self.asset.scene == .stars ? 15.0 : 22.0
                let wy = Float(min(165.0, max(52.0, anchor.y - wyOffset)))
                setText("word", word)
                emit("word", .x, wx)
                emit("word", .y, wy)
                emit("wordIn", .begin, 0)
            }
            self.nextWordMs = docMs + Int64(8500.0 + self.rng() * 1000.0)
        }

        // 9. Per-object wave crest lighting within the 64-input/draw cap.
        var crests: [(x: Double, y: Double, r: Double, q: Double)] = []
        var usedSlots: Set<Int> = []
        var keptWaves: [ActiveWave] = []
        for wave in self.activeWaves.reversed() {
            let key = (wave.isTap ? 10 : 0) + wave.slot
            if usedSlots.contains(key) { continue }
            let curve = wave.isTap ? self.asset.tapCrest : self.asset.voiceCrest
            let age = Double(docMs - wave.startMs) / curve.durationMs
            if age < 0 || age >= 1 { continue }
            usedSlots.insert(key)
            keptWaves.append(wave)
            if !reduced {
                let r = curve.radius(atAge: age)
                let q = wave.strength * min(1.0, (1.0 - age) * 2.8)
                crests.append((wave.x, wave.y, r, q))
            }
        }
        self.activeWaves = keptWaves.reversed()

        let isStars = self.asset.scene == .stars
        let threshold: Float = isStars ? 0.16 : 0.025
        let prop: Player.Property = isStars ? .radius : .fillOpacity
        var candidates: [(index: Int, value: Float, delta: Float)] = []
        candidates.reserveCapacity(self.points.count)
        for i in self.points.indices {
            let p = self.points[i]
            var strength = 0.0
            for c in crests {
                let d = hypot(p.x - c.x, p.y - c.y) - c.r
                let s = c.q * exp(-pow(d / 10.0, 2.0))
                if s > strength { strength = s }
            }
            let raw = isStars ? Double(p.base) * (1.0 + 0.68 * strength) : 0.9 * strength
            let value = Float((raw * 100.0).rounded() / 100.0)
            let prev = self.appliedValues[i]
            let delta = abs(value - prev)
            if (value == p.base && prev != p.base) || delta >= threshold {
                candidates.append((i, value, delta))
            }
        }
        let budget = max(0, Self.maxQueuePerDraw - queued)
        if !candidates.isEmpty && budget > 0 {
            if candidates.count > budget {
                candidates.sort { $0.delta > $1.delta }
            }
            for item in candidates.prefix(budget) {
                emit(self.points[item.index].id, prop, item.value)
                self.appliedValues[item.index] = item.value
            }
        }

        self.maxBatchObserved = max(self.maxBatchObserved, queued)

        // 10. Final SMILe draw.
        #if DEBUG
        let drawStart = self.collectPerf ? self.monotonicSeconds() : 0
        #endif
        var wake: Int64 = 0
        do {
            wake = try self.player.draw(context, docMs, size)
        } catch {
            self.recordError(error, stage: "draw")
        }
        #if DEBUG
        if self.collectPerf && running {
            let end = self.monotonicSeconds()
            if self.perfFirstDrawMs == nil { self.perfFirstDrawMs = docMs }
            self.perfDrawSeconds.append(max(0, end - drawStart))
            if let prev = self.perfLastDrawStart, drawStart >= prev {
                self.perfIntervalSeconds.append(drawStart - prev)
            }
            self.perfLastDrawStart = drawStart
        }
        #endif
        return wake
    }

    #if DEBUG
    func perfSnapshot(size: CGSize) -> WatchSmilePerfSnapshot {
        let sortedDraws = self.perfDrawSeconds.sorted()
        let sortedIntervals = self.perfIntervalSeconds.sorted()
        func pct(_ arr: [Double], _ p: Double) -> Double {
            guard !arr.isEmpty else { return 0 }
            let idx = min(arr.count - 1, Int(Double(arr.count - 1) * p))
            return arr[idx] * 1000.0
        }
        return WatchSmilePerfSnapshot(
            scene: self.asset.scene.rawValue,
            width: Double(size.width),
            height: Double(size.height),
            frames: sortedDraws.count,
            elapsedMs: self.lastDocMs - (self.perfFirstDrawMs ?? self.lastDocMs),
            drawP50Ms: pct(sortedDraws, 0.50),
            drawP95Ms: pct(sortedDraws, 0.95),
            drawP99Ms: pct(sortedDraws, 0.99),
            drawMaxMs: pct(sortedDraws, 1.0),
            intervalP50Ms: pct(sortedIntervals, 0.50),
            intervalP95Ms: pct(sortedIntervals, 0.95),
            intervalMaxMs: pct(sortedIntervals, 1.0),
            errorCount: self.errorCount,
            maxBatchCount: self.maxBatchObserved
        )
    }
    #endif

    private func recordError(_ error: any Error, stage: String) {
        self.errorCount += 1
        self.needsResync = true
        Self.logger.error("watch glow SMILe error at \(stage, privacy: .public): \(String(describing: error), privacy: .public)")
    }
}
