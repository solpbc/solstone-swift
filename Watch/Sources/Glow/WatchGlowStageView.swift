// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

struct WatchGlowStageView: View {
    let scene: WatchGlowScene
    let liveSignal: WatchGlowLiveSignal
    let isVoicePaper: Bool
    let previewPaper: Bool
    let taps: [WatchGlowTapWave]
    let choosing: Bool
    let note: String?
    let noteSeq: Int
    let noteUsesSMILe: Bool
    let began: Date
    let running: Bool
    let dim: Bool
    let reduced: Bool
    let wordsProvider: () -> [String]
    let onOpenFailure: (() -> Void)?

    var body: some View {
        GeometryReader { box in
            WatchSmileStageCanvas(
                size: box.size,
                scene: self.scene,
                liveSignal: self.liveSignal,
                isVoicePaper: self.isVoicePaper,
                previewPaper: self.previewPaper,
                taps: self.taps,
                choosing: self.choosing,
                note: self.note,
                noteSeq: self.noteSeq,
                noteUsesSMILe: self.noteUsesSMILe,
                began: self.began,
                running: self.running,
                dim: self.dim,
                reduced: self.reduced,
                wordsProvider: self.wordsProvider,
                onOpenFailure: self.onOpenFailure
            )
            .id(self.scene)
        }
    }
}

private struct WatchSmileStageCanvas: View {
    let size: CGSize
    let scene: WatchGlowScene
    let liveSignal: WatchGlowLiveSignal
    let isVoicePaper: Bool
    let previewPaper: Bool
    let taps: [WatchGlowTapWave]
    let choosing: Bool
    let note: String?
    let noteSeq: Int
    let noteUsesSMILe: Bool
    let began: Date
    let running: Bool
    let dim: Bool
    let reduced: Bool
    let wordsProvider: () -> [String]
    let onOpenFailure: (() -> Void)?

    @State private var controller: WatchSmileGlowController?

    var body: some View {
        Group {
            if let controller = self.controller {
                if self.dim && self.running && !self.reduced {
                    // Always-On reduced luminance while wrist stays raised: keep Glow
                    // breathing cleanly at watchOS's 1 Hz Always-On cadence.
                    TimelineView(.periodic(from: .now, by: 1.0)) { tick in
                        self.stageCanvas(controller: controller, frameTick: tick.date)
                    }
                } else {
                    // Normal active display: run a steady 30 Hz TimelineView across both voice
                    // paper and tap night modes so animation never degrades to CoreAudio's ~10 Hz
                    // hardware input-tap cadence. Paused on Home or Reduce Motion.
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !self.running || self.reduced)) { tick in
                        self.stageCanvas(controller: controller, frameTick: tick.date)
                    }
                }
            } else {
                let paper = !self.choosing && (self.previewPaper || self.isVoicePaper)
                Color(
                    red: paper ? 254.0 / 255.0 : 2.0 / 255.0,
                    green: paper ? 252.0 / 255.0 : 6.0 / 255.0,
                    blue: paper ? 247.0 / 255.0 : 14.0 / 255.0
                )
            }
        }
        .onAppear {
            if self.controller == nil {
                do {
                    self.controller = try WatchSmileGlowController(
                        scene: self.scene,
                        wordsProvider: self.wordsProvider
                    )
                } catch {
                    self.onOpenFailure?()
                }
            }
        }
    }

    private func stageCanvas(controller: WatchSmileGlowController, frameTick: Date) -> some View {
        Canvas(opaque: true) { context, canvasSize in
            let now = WatchCaptureMonotonicClock.seconds()
            let currentSignal = self.liveSignal.value
            controller.draw(
                in: context,
                size: canvasSize,
                now: now,
                tickDate: frameTick,
                input: currentSignal,
                taps: self.taps,
                choosing: self.choosing,
                previewPaper: self.previewPaper,
                note: self.note,
                noteSeq: self.noteSeq,
                noteUsesSMILe: self.noteUsesSMILe,
                began: self.began,
                running: self.running,
                reduced: self.reduced
            )
        }
    }
}
