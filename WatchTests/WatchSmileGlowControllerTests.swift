// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SwiftUI
import XCTest

nonisolated final class WatchSmileGlowControllerTests: XCTestCase {
    @MainActor
    private func renderFrame(
        controller: WatchSmileGlowController,
        size: CGSize,
        now: TimeInterval,
        tickDate: Date,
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
    ) {
        let view = Canvas(opaque: true) { context, canvasSize in
            controller.draw(
                in: context,
                size: canvasSize,
                now: now,
                tickDate: tickDate,
                input: input,
                taps: taps,
                choosing: choosing,
                previewPaper: previewPaper,
                note: note,
                noteSeq: noteSeq,
                noteUsesSMILe: noteUsesSMILe,
                began: began,
                running: running,
                reduced: reduced
            )
        }
        .frame(width: size.width, height: size.height)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1.0
        _ = renderer.cgImage
    }

    @MainActor
    func testBothBundledR5ScenesLoadStrictCompressSwitchesAndStayWithinBatchCap() throws {
        let starsAsset = try WatchSmileSceneAsset.load(.stars)
        let gardenAsset = try WatchSmileSceneAsset.load(.garden)
        XCTAssertFalse(starsAsset.defaultIsPaper)
        XCTAssertTrue(gardenAsset.defaultIsPaper)
        XCTAssertLessThanOrEqual(starsAsset.toPaper.count, 40)
        XCTAssertLessThanOrEqual(starsAsset.toNight.count, 40)
        XCTAssertLessThanOrEqual(gardenAsset.toPaper.count, 40)
        XCTAssertLessThanOrEqual(gardenAsset.toNight.count, 40)
        XCTAssertFalse(starsAsset.baseStars.isEmpty)
        XCTAssertFalse(gardenAsset.gardenAnchors.isEmpty)

        for scene in WatchGlowScene.allCases {
            var fakeNow: TimeInterval = 100.0
            let controller = try WatchSmileGlowController(
                scene: scene,
                wordsProvider: { ["maya", "santa fe", "pottery"] },
                rng: { 0.42 },
                monotonicSeconds: { fakeNow }
            )
            let began = Date(timeIntervalSince1970: 1_797_850_000)
            let size = CGSize(width: 208, height: 248)

            // Continuous speech over 2.5 seconds -> spawns multiple vA..vE voice rings cleanly.
            var seenVoiceRings: Set<String> = []
            for frame in 0..<60 {
                fakeNow += 0.04
                let tick = began.addingTimeInterval(Double(frame) * 0.04)
                let signal = WatchGlowVoiceSignal(
                    paper: true,
                    level: frame % 4 == 0 ? 0.85 : 0.45,
                    onsetSeq: frame / 10
                )
                self.renderFrame(
                    controller: controller,
                    size: size,
                    now: fakeNow,
                    tickDate: tick,
                    input: signal,
                    taps: [],
                    choosing: false,
                    previewPaper: true,
                    note: nil,
                    noteSeq: 0,
                    noteUsesSMILe: true,
                    began: began,
                    running: true,
                    reduced: false
                )
                for input in controller.lastFrameInputs where input.property == .begin && input.id.hasPrefix("voice") {
                    seenVoiceRings.insert(input.id)
                }
            }
            XCTAssertEqual(controller.errorCount, 0)
            XCTAssertLessThanOrEqual(controller.maxBatchObserved, WatchSmileGlowController.maxQueuePerDraw)
            XCTAssertGreaterThanOrEqual(seenVoiceRings.count, 3, "\(scene) must spawn concurrent vA..vE voice rings")

            // Exact xMidYMid slice inverse mapping for tap ripples (strictly one origin per tap).
            let mappedCenter = WatchSmileGlowController.mapPoint(CGPoint(x: 104, y: 124), in: size)
            XCTAssertEqual(mappedCenter.x, 100, accuracy: 0.01)
            XCTAssertEqual(mappedCenter.y, 100, accuracy: 0.01)

            fakeNow += 0.05
            let tapWave = WatchGlowTapWave(origin: CGPoint(x: 104, y: 124), startMonotonic: fakeNow)
            self.renderFrame(
                controller: controller,
                size: size,
                now: fakeNow,
                tickDate: began.addingTimeInterval(3.0),
                input: .silentNight,
                taps: [tapWave],
                choosing: true,
                previewPaper: false,
                note: "i feel calm",
                noteSeq: 1,
                noteUsesSMILe: true,
                began: began,
                running: true,
                reduced: false
            )
            let tapBegins = controller.lastFrameInputs.filter { $0.property == .begin && $0.id.hasPrefix("tap") }
            XCTAssertEqual(tapBegins.count, 1, "one tap gesture must spawn exactly one ripple origin")
            XCTAssertEqual(controller.errorCount, 0)

            // Always-On 1 Hz cadence advances docMs cleanly without errors.
            let docBefore = controller.lastDocMs
            fakeNow += 1.0
            self.renderFrame(
                controller: controller,
                size: size,
                now: fakeNow,
                tickDate: began.addingTimeInterval(4.0),
                input: .silentNight,
                taps: [],
                choosing: false,
                previewPaper: false,
                note: nil,
                noteSeq: 1,
                noteUsesSMILe: true,
                began: began,
                running: true,
                reduced: false
            )
            XCTAssertGreaterThan(controller.lastDocMs, docBefore)
            XCTAssertEqual(controller.errorCount, 0)

            // Reduce Motion freezes docMs cleanly.
            let frozenDoc = controller.lastDocMs
            fakeNow += 1.0
            self.renderFrame(
                controller: controller,
                size: size,
                now: fakeNow,
                tickDate: began.addingTimeInterval(5.0),
                input: .silentNight,
                taps: [],
                choosing: false,
                previewPaper: false,
                note: nil,
                noteSeq: 1,
                noteUsesSMILe: true,
                began: began,
                running: true,
                reduced: true
            )
            XCTAssertEqual(controller.lastDocMs, frozenDoc)
        }
    }

    @MainActor
    func testEmptyOwnerWordsStoreEmitsZeroFloatingWordsAndNonEmptyEmitsWord() throws {
        var fakeNow: TimeInterval = 50.0
        let emptyController = try WatchSmileGlowController(
            scene: .stars,
            wordsProvider: { [] },
            rng: { 0.5 },
            monotonicSeconds: { fakeNow }
        )
        let began = Date(timeIntervalSince1970: 1_797_850_000)
        let size = CGSize(width: 208, height: 248)
        for step in 0..<60 {
            fakeNow += 0.25
            self.renderFrame(
                controller: emptyController,
                size: size,
                now: fakeNow,
                tickDate: began.addingTimeInterval(Double(step) * 0.25),
                input: WatchGlowVoiceSignal(paper: true, level: 0.3, onsetSeq: step / 10),
                taps: [],
                choosing: false,
                previewPaper: true,
                note: nil,
                noteSeq: 0,
                noteUsesSMILe: true,
                began: began,
                running: true,
                reduced: false
            )
            XCTAssertEqual(emptyController.errorCount, 0)
            XCTAssertTrue(
                emptyController.lastTextSet.allSatisfy { $0.id != "word" },
                "empty words store must emit zero floating words to SMILe element 'word'"
            )
            XCTAssertFalse(
                emptyController.lastFrameInputs.contains(where: { $0.id == "wordIn" && $0.property == .begin }),
                "empty words store must never trigger wordIn animation"
            )
        }

        // Paired positive check: a non-empty owner words store MUST emit `setText("word", ...)` + `wordIn` after 1400 ms.
        var popNow: TimeInterval = 200.0
        let populated = try WatchSmileGlowController(
            scene: .stars,
            wordsProvider: { ["maya", "santa fe"] },
            rng: { 0.5 },
            monotonicSeconds: { popNow }
        )
        var emittedWords: [String] = []
        var sawWordInBegin = false
        for step in 0..<20 {
            popNow += 0.25
            self.renderFrame(
                controller: populated,
                size: size,
                now: popNow,
                tickDate: began.addingTimeInterval(Double(step) * 0.25),
                input: WatchGlowVoiceSignal(paper: true, level: 0.3, onsetSeq: step / 10),
                taps: [],
                choosing: false,
                previewPaper: true,
                note: nil,
                noteSeq: 0,
                noteUsesSMILe: true,
                began: began,
                running: true,
                reduced: false
            )
            XCTAssertEqual(populated.errorCount, 0)
            for item in populated.lastTextSet where item.id == "word" {
                emittedWords.append(item.value)
            }
            if populated.lastFrameInputs.contains(where: { $0.id == "wordIn" && $0.property == .begin }) {
                sawWordInBegin = true
            }
        }
        XCTAssertFalse(emittedWords.isEmpty, "non-empty words store must emit a floating word after 1400 ms")
        XCTAssertTrue(emittedWords.allSatisfy { $0 == "maya" || $0 == "santa fe" })
        XCTAssertTrue(sawWordInBegin, "non-empty words store must trigger wordIn .begin")
    }

    @MainActor
    func testSixtySecondSMILePacingOn42mmAnd46mmSizes() throws {
        let sizes: [(String, CGSize)] = [
            ("42mm", CGSize(width: 187, height: 223)),
            ("46mm", CGSize(width: 208, height: 248)),
        ]
        for (label, size) in sizes {
            for scene in WatchGlowScene.allCases {
                var fakeNow: TimeInterval = 500.0
                let controller = try WatchSmileGlowController(
                    scene: scene,
                    wordsProvider: { ["maya", "santa fe", "pottery", "coffee"] },
                    rng: { 0.37 },
                    monotonicSeconds: { fakeNow }
                )
                let began = Date(timeIntervalSince1970: 1_797_850_000)
                // 60 s at 25 Hz (every 4th frame rendered for fast CI while advancing the full 60 s timeline).
                let totalSteps = 300 // 0.20 s per step = 60.0 s full voice + tap session
                for step in 0..<totalSteps {
                    fakeNow += 0.20
                    let inTap = step >= 200
                    let signal = inTap
                        ? WatchGlowVoiceSignal.silentNight
                        : WatchGlowVoiceSignal(
                            paper: true,
                            level: 0.25 + 0.55 * abs(sin(Double(step) * 0.35)),
                            onsetSeq: step / 5
                        )
                    let taps = (step == 210 || step == 240)
                        ? [WatchGlowTapWave(origin: CGPoint(x: size.width * 0.5, y: size.height * 0.5), startMonotonic: fakeNow)]
                        : []
                    self.renderFrame(
                        controller: controller,
                        size: size,
                        now: fakeNow,
                        tickDate: began.addingTimeInterval(Double(step) * 0.20),
                        input: signal,
                        taps: taps,
                        choosing: inTap,
                        previewPaper: !inTap,
                        note: step == 240 ? "i feel calm" : nil,
                        noteSeq: step >= 240 ? 1 : 0,
                        noteUsesSMILe: true,
                        began: began,
                        running: true,
                        reduced: false
                    )
                }
                XCTAssertEqual(controller.errorCount, 0, "\(label) \(scene) had SMILe errors over 60 s")
                XCTAssertLessThanOrEqual(
                    controller.maxBatchObserved,
                    WatchSmileGlowController.maxQueuePerDraw,
                    "\(label) \(scene) exceeded 64-input batch cap"
                )
                XCTAssertGreaterThanOrEqual(controller.lastDocMs, 59_500, "\(label) \(scene) must reach 60 s timeline")
            }
        }
    }

    @MainActor
    func testVoiceModeMaintains30HzProgressionUnder100msPCMCallbacks() throws {
        // Real watchOS AVAudioInputNode taps deliver ~100 ms (~10 Hz) buffers.
        // Verify 30 Hz Canvas draws reading WatchGlowLiveSignal advance docMs smoothly at 30 Hz
        // and spawn concurrent voice rings across 3 s without degrading to 10 Hz.
        let liveSignal = WatchGlowLiveSignal()
        liveSignal.value = WatchGlowVoiceSignal(paper: true, level: 0.0, onsetSeq: 0)
        var fakeNow: TimeInterval = 300.0
        let controller = try WatchSmileGlowController(
            scene: .stars,
            wordsProvider: { ["maya"] },
            rng: { 0.4 },
            monotonicSeconds: { fakeNow }
        )
        let began = Date(timeIntervalSince1970: 1_797_850_000)
        let size = CGSize(width: 208, height: 248)
        var previousDocMs: Int64 = -1
        var distinctFrameTimestamps = 0
        var voiceRings: Set<String> = []

        for frame in 0..<90 {
            fakeNow += 1.0 / 30.0
            // Update audio signal only every 3rd frame (~100 ms / 10 Hz hardware tap cadence).
            if frame % 3 == 0 {
                let burst = frame / 3
                liveSignal.value = WatchGlowVoiceSignal(
                    paper: true,
                    level: burst % 2 == 0 ? 0.82 : 0.42,
                    onsetSeq: burst / 4
                )
            }
            self.renderFrame(
                controller: controller,
                size: size,
                now: fakeNow,
                tickDate: began.addingTimeInterval(Double(frame) / 30.0),
                input: liveSignal.value,
                taps: [],
                choosing: false,
                previewPaper: true,
                note: nil,
                noteSeq: 0,
                noteUsesSMILe: true,
                began: began,
                running: true,
                reduced: false
            )
            if controller.lastDocMs > previousDocMs {
                distinctFrameTimestamps += 1
                previousDocMs = controller.lastDocMs
            }
            for input in controller.lastFrameInputs where input.property == .begin && input.id.hasPrefix("voice") {
                voiceRings.insert(input.id)
            }
        }

        XCTAssertEqual(controller.errorCount, 0)
        XCTAssertEqual(distinctFrameTimestamps, 90, "every 30 Hz canvas frame must advance docMs despite 100 ms audio callbacks")
        XCTAssertGreaterThanOrEqual(controller.lastDocMs, 2_900)
        XCTAssertGreaterThanOrEqual(voiceRings.count, 3, "30 Hz voice stage must spawn concurrent voice rings under 100 ms PCM input")
    }

    @MainActor
    func testNightSkyBeforeGuideCommitEmitsZeroFloatingWords() throws {
        var fakeNow: TimeInterval = 400.0
        let controller = try WatchSmileGlowController(
            scene: .stars,
            wordsProvider: { ["zoe", "maya"] },
            rng: { 0.5 },
            monotonicSeconds: { fakeNow }
        )
        let began = Date(timeIntervalSince1970: 1_797_850_000)
        let size = CGSize(width: 208, height: 248)

        // First-open pull on night sky before guide commits: choosing is false, previewPaper is false,
        // input is silentNight -> wantPaper is false, so zero floating words may appear.
        for step in 0..<24 {
            fakeNow += 0.25
            self.renderFrame(
                controller: controller,
                size: size,
                now: fakeNow,
                tickDate: began.addingTimeInterval(Double(step) * 0.25),
                input: .silentNight,
                taps: [],
                choosing: false,
                previewPaper: false,
                note: nil,
                noteSeq: 0,
                noteUsesSMILe: true,
                began: began,
                running: true,
                reduced: false
            )
            XCTAssertEqual(controller.errorCount, 0)
            XCTAssertTrue(
                controller.lastTextSet.allSatisfy { $0.id != "word" },
                "night sky must emit zero floating words even when wordsStore is populated"
            )
            XCTAssertFalse(
                controller.lastFrameInputs.contains(where: { $0.id == "wordIn" && $0.property == .begin }),
                "night sky must never trigger wordIn animation"
            )
        }
    }
}
