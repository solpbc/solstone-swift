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
