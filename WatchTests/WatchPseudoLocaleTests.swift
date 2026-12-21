// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WidgetKit
import XCTest

nonisolated final class WatchPseudoLocaleTests: XCTestCase {
    private struct ReportEntry: Codable {
        let id: String
        let scope: String
        let text: String
    }

    private struct Report: Codable {
        let entries: [ReportEntry]
        let scenarios: [String]
        let renders: [String]
        let canaries: [String: Bool]
    }

    @MainActor
    func testWatchPseudoLocaleSweepAndRenders() throws {
        guard ProcessInfo.processInfo.environment["SOLSTONE_PSEUDO_LOCALE"] == "1" else {
            throw XCTSkip("Run via make pseudo-locale (sets SOLSTONE_PSEUDO_LOCALE=1).")
        }

        let reportPath = try XCTUnwrap(ProcessInfo.processInfo.environment["SOLSTONE_PSEUDO_LOCALE_REPORT"])
        let pngDir = try XCTUnwrap(ProcessInfo.processInfo.environment["SOLSTONE_PSEUDO_LOCALE_PNG_DIR"])
        let pngURL = URL(fileURLWithPath: pngDir, isDirectory: true)
        try FileManager.default.createDirectory(at: pngURL, withIntermediateDirectories: true)

        var entries: [ReportEntry] = []
        var scenarios = Set<String>()
        var renders: [String] = []
        var canaries: [String: Bool] = [:]

        func record(_ id: String, _ text: String) {
            entries.append(ReportEntry(id: id, scope: "ui", text: text))
        }

        let sample = AppStrings.ios_app_audio()
        let canaryOk = sample.contains("⟦") && sample.contains("⟧")
        canaries["watch_tests"] = canaryOk
        scenarios.insert("canary.watch_tests")
        record("canary.watch_tests", sample)

        let now = Date(timeIntervalSinceReferenceDate: 0)
        let states: [(name: String, snapshot: WatchComplicationSnapshot?)] = [
            (
                "healthy",
                WatchComplicationSnapshot(
                    presentation: WatchCaptureOwnerPresentation(status: .active, queuedCount: 0, isSessionRunning: true, sessionStartedAt: now),
                    isReachable: true
                )
            ),
            (
                "attention",
                WatchComplicationSnapshot(
                    presentation: WatchCaptureOwnerPresentation(status: .needsAttention(.diskFull), queuedCount: 2),
                    isReachable: false
                )
            ),
            (
                "paused",
                WatchComplicationSnapshot(
                    presentation: WatchCaptureOwnerPresentation(status: .off, queuedCount: 0),
                    isReachable: true
                )
            ),
            (
                "connecting",
                WatchComplicationSnapshot(
                    presentation: WatchCaptureOwnerPresentation(status: .enrolling, queuedCount: 0),
                    isReachable: true
                )
            ),
            ("offline", nil),
        ]

        for item in states {
            scenarios.insert("state.complication.\(item.name)")
            if let snap = item.snapshot {
                record("state.complication.\(item.name).word", snap.stateWord)
                if let handoff = snap.handoffLine {
                    record("state.complication.\(item.name).handoff", handoff)
                }
                if let sub = snap.handoffSubtext {
                    record("state.complication.\(item.name).subtext", sub)
                }
                if let trust = snap.trustLine {
                    record("state.complication.\(item.name).trust", trust)
                }
            } else {
                record("state.complication.offline.headline", SourceVocabulary.watchComplicationUnknownHeadline)
                record("state.complication.offline.detail", SourceVocabulary.watchComplicationUnknownDetail)
            }
            record("state.complication.\(item.name).inline", watchComplicationInlineText(for: item.snapshot))
        }

        let faceCases: [(name: String, status: WatchCaptureRuntimeStatus, queued: Int, reachable: Bool)] = [
            ("active", .active, 0, true),
            ("off", .off, 1, true),
            ("enrolling", .enrolling, 0, true),
            ("attention", .needsAttention(.diskFull), 3, false),
        ]
        for fc in faceCases {
            let face = watchFaceModel(
                for: WatchCaptureOwnerPresentation(
                    status: fc.status,
                    queuedCount: fc.queued,
                    isSessionRunning: fc.status == .active,
                    sessionStartedAt: fc.status == .active ? now : nil
                ),
                isReachable: fc.reachable
            )
            scenarios.insert("state.watch_face.\(fc.name)")
            record("state.watch_face.\(fc.name).word", face.stateWord)
            record("state.watch_face.\(fc.name).link", face.linkLine)
            if let trust = face.trustLine {
                record("state.watch_face.\(fc.name).trust", trust)
            }
            for row in face.detailRows {
                record("state.watch_face.\(fc.name).row.\(row.label)", row.label)
            }
        }

        // Render watch complication text layouts explicitly because SwiftUI's read-only
        // widgetFamily environment defaults to accessoryCircular inside hostless ImageRenderer.
        for item in states {
            let rect = HStack(alignment: .center, spacing: 6) {
                Image(systemName: "sun.max.fill")
                    .foregroundStyle(.orange)
                    .frame(width: 16, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    if let snap = item.snapshot {
                        Text(snap.stateWord)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if let handoff = snap.handoffLine {
                            Text(handoff)
                                .font(.caption2)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        if let sub = snap.handoffSubtext ?? snap.trustLine {
                            Text(sub)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .minimumScaleFactor(0.75)
                        }
                    } else {
                        Text(SourceVocabulary.watchComplicationUnknownHeadline)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Text(SourceVocabulary.watchComplicationUnknownDetail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .minimumScaleFactor(0.75)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(6)
            .background(Color.black)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            let rectName = "watch-rect-\(item.name).png"
            try savePNG(rect, size: CGSize(width: 180, height: 78), to: pngURL.appendingPathComponent(rectName))
            renders.append(rectName)
        }

        let inlineView = Text(watchComplicationInlineText(for: states[1].snapshot))
            .font(.caption2)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 4)
            .background(Color.black)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
        try savePNG(inlineView, size: CGSize(width: 180, height: 28), to: pngURL.appendingPathComponent("watch-inline-attention.png"))
        renders.append("watch-inline-attention.png")

        let attnFace = watchFaceModel(
            for: WatchCaptureOwnerPresentation(status: .needsAttention(.diskFull), queuedCount: 3),
            isReachable: false
        )
        let panel = VStack(alignment: .leading, spacing: 6) {
            Text(attnFace.stateWord).font(.headline)
            ForEach(attnFace.detailRows, id: \.label) { row in
                HStack {
                    Text(row.label).font(.caption)
                    Spacer()
                    Text("\(row.value)").font(.caption.monospacedDigit())
                }
            }
            if let sub = attnFace.compactHandoff?.subtext {
                Text(sub).font(.caption2).foregroundStyle(.secondary)
            }
            Text(attnFace.linkLine).font(.caption)
            if let trust = attnFace.trustLine {
                Text(trust).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color.black)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        try savePNG(panel, size: CGSize(width: 208, height: 248), to: pngURL.appendingPathComponent("watch-panel-attention-46mm.png"))
        renders.append("watch-panel-attention-46mm.png")

        // Apple Watch Glow scenarios (guide card, localized root categories, mic pills, open/save errors).
        scenarios.insert("state.watch_glow.guide")
        record("state.watch_glow.guide.title", AppStrings.ios_glow_guide_mobile_title())
        record("state.watch_glow.guide.body", AppStrings.ios_glow_guide_watch_body())
        record("state.watch_glow.guide.tap", AppStrings.ios_glow_guide_watch_tap())
        record("state.watch_glow.guide.finish", AppStrings.ios_glow_guide_watch_finish())
        record("state.watch_glow.guide.open_apple", AppStrings.ios_glow_guide_watch_open_apple())
        record("state.watch_glow.guide.cta", AppStrings.ios_glow_guide_mobile_cta())

        scenarios.insert("state.watch_glow.categories")
        for category in WatchGlowTappedCategory.allCases {
            record("state.watch_glow.category.\(category.rawValue)", WatchGlowTapSession.localizedCategoryLabel(category))
        }
        record("state.watch_glow.pending", AppStrings.ios_glow_watch_pending())
        func recordNotes(_ choices: [WatchGlowQuickNotes.Choice], path: [String]) {
            for choice in choices {
                let here = path + [choice.id]
                let key = here.joined(separator: ".")
                record("state.watch_glow.note.\(key).label", WatchGlowQuickNotes.text(here, .label))
                if choice.tile == true { record("state.watch_glow.note.\(key).tile", WatchGlowQuickNotes.text(here, .tile)) }
                if choice.isLeaf { record("state.watch_glow.note.\(key).note", WatchGlowQuickNotes.text(here, .note)) }
                if choice.dyn != nil {
                    let note = WatchGlowQuickNotes.composedNote(here, word: "3")
                    XCTAssertFalse(note.contains("\u{2068}") || note.contains("\u{2069}"))
                    record("state.watch_glow.note.\(key).template", note)
                }
                if choice.dynLabel == true { record("state.watch_glow.note.\(key).row", WatchGlowQuickNotes.text(here, .row, "3")) }
                recordNotes(choice.choices ?? [], path: here)
            }
        }
        for root in try WatchGlowQuickNotes.loadBundled().categories {
            recordNotes(root.choices ?? [], path: [root.id])
        }
        record("state.watch_glow.tap.recent", AppStrings.ios_glow_watch_tap_recent())
        record("state.watch_glow.tap.voice", AppStrings.ios_glow_watch_tap_voice())

        scenarios.insert("state.watch_glow.mic_pills")
        record("state.watch_glow.mic.denied", AppStrings.ios_glow_watch_state_micdenied())
        record("state.watch_glow.mic.denied_help", AppStrings.ios_glow_watch_state_micdenied_help())
        record("state.watch_glow.mic.unavailable", AppStrings.ios_glow_watch_state_micunavailable())
        record("state.watch_glow.mic.lost", AppStrings.ios_glow_watch_state_miclost())

        scenarios.insert("state.watch_glow.errors")
        record("state.watch_glow.error.open_failed", AppStrings.ios_glow_state_openfailed())
        record("state.watch_glow.error.storage_full", AppStrings.ios_glow_state_savefailed_storagefull())
        record("state.watch_glow.error.save_generic", AppStrings.ios_glow_state_savefailed_generic())

        let guideView = VStack(alignment: .leading, spacing: 8) {
            Text(AppStrings.ios_glow_guide_mobile_title())
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Text(AppStrings.ios_glow_guide_watch_body())
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(AppStrings.ios_glow_guide_watch_tap())
                Text(AppStrings.ios_glow_guide_watch_finish())
                Text(AppStrings.ios_glow_guide_watch_open_apple())
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.76))
            .fixedSize(horizontal: false, vertical: true)
            Text(AppStrings.ios_glow_guide_mobile_cta())
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(.white.opacity(0.92), in: Capsule())
        }
        .padding(12)
        .frame(width: 208, alignment: .leading)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        try savePNG(guideView, size: CGSize(width: 208, height: 280), to: pngURL.appendingPathComponent("watch-glow-guide-46mm.png"))
        renders.append("watch-glow-guide-46mm.png")

        let report = Report(
            entries: entries,
            scenarios: scenarios.sorted(),
            renders: renders,
            canaries: canaries
        )
        let data = try JSONEncoder().encode(report)
        try data.write(to: URL(fileURLWithPath: reportPath), options: .atomic)
    }

    @MainActor
    private func savePNG<V: View>(_ view: V, size: CGSize, to url: URL) throws {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2
        renderer.isOpaque = true
        guard let cgImage = renderer.cgImage else {
            throw NSError(domain: "WatchPseudoLocaleTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "ImageRenderer returned nil cgImage for \(url.lastPathComponent)"])
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "WatchPseudoLocaleTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "CGImageDestinationCreateWithURL failed for \(url.lastPathComponent)"])
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "WatchPseudoLocaleTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "CGImageDestinationFinalize failed for \(url.lastPathComponent)"])
        }
    }
}
