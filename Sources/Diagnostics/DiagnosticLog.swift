// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import UIKit
import os

nonisolated private let diagnosticLogLogger = Logger(subsystem: "app.solstone.swift", category: "diagnostics")

@Observable
final class DiagnosticLog {
    nonisolated private static let exportFileName = "solstone-diagnostics.txt"

    private(set) var events: [DiagnosticEvent] = []
    /// Each source's own account of what it is doing and, when it needs attention, why. Asked
    /// when the owner copies or shares the report; a source with nothing to say returns no lines.
    @ObservationIgnored var sourceDiagnostics: [@MainActor () async -> [String]] = []
    private let capacity: Int
    private let protectedFloor: Int
    private let defaults: UserDefaults?
    private static let journalLinkKey = "diagnostics.journalLinkEvents"
    private var journalLinkEvents: [JournalLinkEvent]
    /// Journal-event rows for the shared snapshot. Nil until the app attaches the store.
    var journalEvents: JournalEventStore? = nil
    /// Reads the journal-event section, composes and redacts the report. It runs off the main
    /// actor; tests replace it to show that.
    @ObservationIgnored var reportComposer: @Sendable ([String], JournalEventStore?, Date) -> String = {
        DiagnosticLog.composeReport(head: $0, journalEvents: $1, now: $2)
    }

    init(capacity: Int = 200, protectedFloor: Int = 40, defaults: UserDefaults? = nil) {
        self.capacity = capacity
        self.protectedFloor = protectedFloor
        self.defaults = defaults
        self.journalLinkEvents = defaults?.data(forKey: Self.journalLinkKey)
            .flatMap { try? JSONDecoder().decode([JournalLinkEvent].self, from: $0) } ?? []
    }

    /// Keep only the latest observation of each kind, independently of proxy lifetime
    /// and the noisy in-memory event ring. These are history, never a current diagnosis.
    func noteJournalLinkEvent(_ kind: JournalLinkEventKind, at timestamp: Date = Date()) {
        if self.journalLinkEvents.contains(where: { $0.kind == kind && $0.timestamp > timestamp }) { return }
        self.journalLinkEvents = self.recentJournalLinkEvents(now: timestamp)
            .filter { $0.kind != kind }
        self.journalLinkEvents.append(JournalLinkEvent(kind: kind, timestamp: timestamp))
        if let data = try? JSONEncoder().encode(self.journalLinkEvents) {
            self.defaults?.set(data, forKey: Self.journalLinkKey)
        }
    }

    func recentJournalLinkEvents(now: Date = Date()) -> [JournalLinkEvent] {
        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        return self.journalLinkEvents.filter { $0.timestamp >= cutoff }
            .sorted { $0.timestamp > $1.timestamp }
    }

    func journalLinkReport(now: Date = Date()) -> String {
        self.recentJournalLinkEvents(now: now).map(\.reportLine).joined(separator: "\n")
    }

    func append(_ event: DiagnosticEvent) {
        self.events.append(event)
        while self.events.count > self.capacity {
            let protectedCount = self.events.reduce(into: 0) {
                if self.isProtected($1.category) {
                    $0 += 1
                }
            }
            if protectedCount > self.protectedFloor {
                self.events.removeFirst()
            } else if let idx = self.events.firstIndex(where: { !self.isProtected($0.category) }) {
                self.events.remove(at: idx)
            } else {
                self.events.removeFirst()
            }
        }
    }

    private func isProtected(_ c: DiagnosticCategory) -> Bool {
        c == .tunnel || c == .network || c == .journal
    }

    func append(
        category: DiagnosticCategory,
        severity: DiagnosticSeverity = .info,
        message: String,
        detail: String? = nil
    ) {
        self.append(DiagnosticEvent(
            category: category,
            severity: severity,
            message: message,
            detail: detail
        ))
    }

    func clear() {
        self.events.removeAll()
        self.journalLinkEvents.removeAll()
        self.defaults?.removeObject(forKey: Self.journalLinkKey)
    }

    func filtered(by categories: Set<DiagnosticCategory>) -> [DiagnosticEvent] {
        if categories.count == DiagnosticCategory.allCases.count {
            return self.events
        }
        return self.events.filter { categories.contains($0.category) }
    }

    /// The report as copy and share give it: main-actor state is read here, then the journal-event
    /// section, redaction and composition run off the main actor.
    func report(tunnel: TunnelManager, syncState: [String], now: Date) async -> String {
        var sourceLines: [String] = []
        for provider in self.sourceDiagnostics {
            sourceLines.append(contentsOf: await provider())
        }
        let head = self.reportHead(tunnel: tunnel, syncState: syncState, sourceLines: sourceLines, now: now)
        let store = self.journalEvents
        let composer = self.reportComposer
        return await Task.detached { composer(head, store, now) }.value
    }

    /// Builds the report and writes the export file, both off the main actor.
    func exportFile(tunnel: TunnelManager, syncState: [String], now: Date) async -> URL? {
        let report = await self.report(tunnel: tunnel, syncState: syncState, now: now)
        return await Task.detached { DiagnosticLog.writeExport(report) }.value
    }

    /// The same report, composed synchronously on the calling actor, without the sources block
    /// (its providers are async). Tests use it; the app's copy and share go through `report`.
    func snapshot(tunnel: TunnelManager, syncState: [String] = []) -> String {
        let now = Date()
        return Self.composeReport(
            head: self.reportHead(tunnel: tunnel, syncState: syncState, sourceLines: [], now: now),
            journalEvents: self.journalEvents,
            now: now
        )
    }

    nonisolated static func composeReport(head: [String], journalEvents: JournalEventStore?, now: Date) -> String {
        var lines = head
        if let journalEvents {
            lines.append("---")
            lines.append(journalEvents.diagnosticSection(now: now))
        }
        return Self.redact(lines.joined(separator: "\n"))
    }

    private func reportHead(tunnel: TunnelManager, syncState: [String], sourceLines: [String], now: Date) -> [String] {
        // Pinned like the segment writers: the phone's own clock preferences (a forced 12-hour
        // clock, a non-Gregorian calendar) otherwise rewrite this fixed format.
        let formatter = DateFormatter()
        SegmentWireTimeFormatter.configure(formatter)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"

        var lines: [String] = []
        lines.append(AppStrings.ios_diagnostics_reporthead5())
        lines.append(formatter.string(from: now))
        lines.append(AppStrings.ios_diagnostics_reporthead3("\(tunnel.state)"))
        let reconnectBreakdown = AppStrings.joinedComma(ReconnectReasonBucket.allCases.map { AppStrings.ios_diagnostics_reconnect_bucket($0.exportLabel, String(tunnel.reconnectReasonCounts[$0] ?? 0)) })
        lines.append(AppStrings.ios_diagnostics_reporthead8("\(tunnel.reconnectCount)", "\(reconnectBreakdown)"))
        lines.append(AppStrings.ios_diagnostics_reporthead7("\(tunnel.reconnectCountLastFiveMinutes())"))
        let inboundFaultBreakdown = tunnel.inboundClosedFaultCounts.isEmpty
            ? AppStrings.ios_presentation_diagnosticlog_n14()
            : tunnel.inboundClosedFaultCounts
                .sorted { $0.key < $1.key }
                .map { "\($0.key) \($0.value)" }
                .joined(separator: ", ")
        lines.append(AppStrings.ios_diagnostics_reporthead6("\(inboundFaultBreakdown)"))
        lines.append(contentsOf: tunnel.diagnosticSnapshotLines())
        let linkReport = self.journalLinkReport(now: now)
        if !linkReport.isEmpty {
            lines.append(AppStrings.ios_diagnostics_reporthead4())
            lines.append(linkReport)
        }

        let network: String
        switch tunnel.currentInterfaceIsWiFi {
        case true: network = AppStrings.ios_presentation_diagnosticlog_n18()
        case false: network = AppStrings.ios_presentation_diagnosticlog_n19()
        case nil: network = AppStrings.ios_presentation_diagnosticlog_n20()
        }
        lines.append(AppStrings.ios_diagnostics_network("\(network)"))

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let iosVersion = UIDevice.current.systemVersion
        lines.append(AppStrings.ios_diagnostics_reporthead2("\(version)", "\(build)", "\(iosVersion)"))

        if !sourceLines.isEmpty {
            lines.append("--- sources ---")
            lines.append(contentsOf: sourceLines)
        }
        if !syncState.isEmpty {
            lines.append(contentsOf: syncState)
        }

        lines.append("---")

        if self.events.isEmpty {
            lines.append(AppStrings.ios_diagnostics_reporthead())
        } else {
            for event in self.events.reversed() {
                let ts = formatter.string(from: event.timestamp)
                var line = AppStrings.ios_frame_diagnosticlog_n197("\(ts)", "\(event.category.rawValue)", "\(event.message)")
                if let detail = event.detail {
                    line = AppStrings.ios_diagnostics_event_detail(line, detail)
                }
                lines.append(line)
            }
        }
        return lines
    }

    nonisolated static func redact(_ s: String) -> String {
        let redacted = "‹redacted›"
        let sensitiveKeyPattern = #"pass"# + #"word"# + #"|secret|credential|token|ingest[_]?key|apikey"#
        let rules: [(pattern: String, template: String)] = [
            (#"(?im)(\bAuthorization\s*[:=]\s*)(Bearer\s+)?[^\r\n]+"#, "$1$2\(redacted)"),
            (#"(?i)\bBearer\s+[^\s,;"')\]}]+"#, "Bearer \(redacted)"),
            (#"(?i)(\b[\w.-]*(?:\#(sensitiveKeyPattern))[\w.-]*\b\s*=\s*)[^\s,;&]+"#, "$1\(redacted)"),
            (#"(?i)(\b[\w.-]*(?:\#(sensitiveKeyPattern))[\w.-]*\b\s*:\s*)[^\s,;}]+"#, "$1\(redacted)"),
            (#"(?i)("[\w.-]*(?:\#(sensitiveKeyPattern))[\w.-]*"\s*:\s*")[^"\r\n]*(")"#, "$1\(redacted)$2"),
        ]

        var output = s
        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { continue }
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                range: range,
                withTemplate: rule.template
            )
        }
        return output
    }

    nonisolated private static func writeExport(_ report: String) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(Self.exportFileName, isDirectory: false)
        do {
            try Data(report.utf8).write(to: url, options: [.atomic])
            return url
        } catch {
            diagnosticLogLogger.error("diagnostic export failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}
