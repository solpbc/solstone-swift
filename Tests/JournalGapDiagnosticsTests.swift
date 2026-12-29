// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

/// Diagnostics name the fault and the loss, and a bad file does not hide a later loss.
@MainActor
final class JournalGapDiagnosticsTests: XCTestCase {
    private var tempDirectory: URL!
    private var events: JournalEventStore!
    private let now = Date()

    override func setUp() async throws {
        try await super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JournalGapDiagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        let mobile = self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true)
        self.events = JournalEventStore(rootURL: JournalEventStore.directory(besideMobileSegmentRoot: mobile))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.events = nil
        self.tempDirectory = nil
        try await super.tearDown()
    }

    func testSnapshotNamesTheFaultTheLossTheImportAndTheCollapsedFault() async throws {
        let segmentID = UUID()
        try self.events.recordDiagnostic(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_writer_failed",
            captureAt: self.now,
            now: self.now,
            writerFault: true
        )
        try self.events.recordDiagnostic(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_writer_failed",
            captureAt: self.now,
            now: self.now,
            writerFault: true
        )
        try self.events.recordDiagnostic(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_writer_failed",
            captureAt: self.now,
            now: self.now
        )
        try self.events.recordLoss(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_capture_unfinished",
            captureAt: self.now,
            now: self.now
        )
        try self.events.writeImportComplete(imported: 2, skipped: 1)

        let faultID = JournalEventStore.diagnosticID(segmentID: segmentID, source: .audio, reason: "audio_writer_failed", writerFault: true)
        let publishID = JournalEventStore.diagnosticID(segmentID: segmentID, source: .audio, reason: "audio_writer_failed", writerFault: false)
        guard case .events(let rows) = self.events.readEvents() else {
            return XCTFail("journal events unreadable")
        }
        let fault = try XCTUnwrap(rows.first { $0.id == faultID })
        let publish = try XCTUnwrap(rows.first { $0.id == publishID })
        XCTAssertEqual(fault.count, 2)
        XCTAssertEqual(publish.count, 1)
        XCTAssertTrue(fault.id.hasSuffix("-fault"))
        XCTAssertFalse(publish.id.hasSuffix("-fault"))
        XCTAssertEqual(fault.reason, publish.reason)

        let log = DiagnosticLog()
        log.journalEvents = self.events
        let text = await log.report(tunnel: TunnelManager(), syncState: [], now: Date())
        XCTAssertEqual(text.components(separatedBy: "audio_writer_failed").count - 1, 2)
        XCTAssertTrue(text.contains("audio_capture_unfinished"))
        XCTAssertTrue(text.contains("loss"))
        XCTAssertTrue(text.contains("diagnostic"))
        XCTAssertTrue(text.contains("Import: complete, 2 imported, 1 skipped"))
        XCTAssertFalse(text.contains("-fault"))
        XCTAssertTrue(text.contains("count=2"))
        XCTAssertTrue(text.contains("first="))
        XCTAssertTrue(text.contains("last="))
        let sectionLines = self.events.diagnosticSection(now: self.now).split(separator: "\n").map(String.init)
        XCTAssertFalse(sectionLines.contains { $0.hasSuffix(" seen") || $0.hasSuffix(" unseen") })
    }

    func testSingleDiagnosticRowPrintsItsDetail() throws {
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_interruption_ended",
            captureAt: nil,
            now: self.now,
            detail: JournalEventDetail(interruptionDuration: 4)
        )
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_configuration_change",
            captureAt: nil,
            now: self.now,
            detail: JournalEventDetail(configurationRestartSuccesses: 2, configurationRestartFailures: 1)
        )
        let text = self.events.diagnosticSection(now: self.now)
        XCTAssertTrue(text.contains("interruption_duration=4"))
        XCTAssertTrue(text.contains("configuration_restart_successes=2"))
        XCTAssertTrue(text.contains("configuration_restart_failures=1"))
        XCTAssertFalse(text.contains("count="))
    }

    func testARepeatedFaultKeepsItsLatestMessageAndFrameCounts() throws {
        for (message, frames) in [("first\nline", 10), ("second", 20)] {
            try self.events.recordDiagnostic(
                segmentID: nil,
                source: .screencast,
                reason: "finalize_timeout",
                captureAt: nil,
                now: self.now,
                detail: JournalEventDetail(message: message, acceptedFrames: frames, droppedFrames: 1)
            )
        }
        let text = self.events.diagnosticSection(now: self.now)
        XCTAssertTrue(text.contains("count=2"), text)
        XCTAssertTrue(text.contains("accepted_frames=20"), text)
        XCTAssertTrue(text.contains("dropped_frames=1"), text)
        XCTAssertTrue(text.contains("message=\"second\""), text)
        XCTAssertFalse(text.contains("first line"), text)
    }

    func testCollapsedObserverFaultExportsCountTimesAndDetail() throws {
        let first = self.now.addingTimeInterval(-120)
        let last = self.now
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_interruption_ended",
            captureAt: nil,
            now: first,
            detail: JournalEventDetail(interruptionDuration: 3)
        )
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_interruption_ended",
            captureAt: nil,
            now: last,
            detail: JournalEventDetail(interruptionDuration: 5)
        )
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_configuration_change",
            captureAt: nil,
            now: first,
            detail: JournalEventDetail(configurationRestartSuccesses: 1, configurationRestartFailures: 0)
        )
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_configuration_change",
            captureAt: nil,
            now: last,
            detail: JournalEventDetail(configurationRestartSuccesses: 2, configurationRestartFailures: 1)
        )
        let text = self.events.diagnosticSection(now: self.now)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = .current
        formatter.timeZone = Calendar.current.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        XCTAssertTrue(text.contains("count=2"))
        XCTAssertTrue(text.contains("first=\(formatter.string(from: first))"))
        XCTAssertTrue(text.contains("last=\(formatter.string(from: last))"))
        XCTAssertTrue(text.contains("interruption_duration=8"))
        XCTAssertTrue(text.contains("configuration_restart_successes=3"))
        XCTAssertTrue(text.contains("configuration_restart_failures=1"))
        XCTAssertFalse(text.contains("-fault"))
    }

    func testCorruptFileIsSetAsideAndANewLossStillShows() throws {
        let losses = self.events.rootURL.appendingPathComponent("losses", isDirectory: true)
        try FileManager.default.createDirectory(at: losses, withIntermediateDirectories: true)
        let corrupt = losses.appendingPathComponent("\(UUID().uuidString)-audio.json")
        try Data("{".utf8).write(to: corrupt)
        _ = self.events.readEvents()
        XCTAssertFalse(FileManager.default.fileExists(atPath: corrupt.path))
        let aside = self.events.rootURL.appendingPathComponent("aside", isDirectory: true)
        let asideFiles = try FileManager.default.contentsOfDirectory(at: aside, includingPropertiesForKeys: nil)
        XCTAssertEqual(asideFiles.count, 1)

        let segmentID = UUID()
        try self.events.recordLoss(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_capture_unfinished",
            captureAt: self.now,
            now: self.now
        )
        let expectedID = JournalEventStore.lossID(segmentID: segmentID, source: .audio)
        guard case .events(let rows) = self.events.readEvents() else {
            return XCTFail("journal events unreadable")
        }
        XCTAssertEqual(rows.map(\.id), [expectedID])
        let section = self.events.diagnosticSection(now: self.now)
        XCTAssertTrue(section.contains("audio_capture_unfinished"))
        XCTAssertFalse(section.contains(" unseen"))
        XCTAssertFalse(section.contains(" seen"))
    }

    func testReadErrorLeavesTheFileAndALaterReadReturnsIt() throws {
        let segmentID = UUID()
        try self.events.recordLoss(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_capture_unfinished",
            captureAt: self.now,
            now: self.now
        )
        let id = JournalEventStore.lossID(segmentID: segmentID, source: .audio)
        let file = self.events.rootURL
            .appendingPathComponent("losses", isDirectory: true)
            .appendingPathComponent("\(JournalEventStore.fileName(for: id)).json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        guard case .events(let hidden) = self.events.readEvents() else {
            return XCTFail("a single unreadable file made the store unreadable")
        }
        XCTAssertFalse(hidden.contains { $0.id == id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let aside = self.events.rootURL.appendingPathComponent("aside", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        guard case .events(let restored) = self.events.readEvents() else {
            return XCTFail("journal events unreadable")
        }
        XCTAssertTrue(restored.contains { $0.id == id })
    }

    func testUndecodableDiagnosticIsSetAsideAndAReadErrorLeavesTheFile() throws {
        let blockedSegment = UUID()
        let blockedID = JournalEventStore.diagnosticID(
            segmentID: blockedSegment,
            source: .audio,
            reason: "audio_writer_failed",
            writerFault: false
        )
        let blocked = self.diagnosticFile(id: blockedID)
        try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        let blockedBytes = Data("still-here".utf8)
        try blockedBytes.write(to: blocked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blocked.path) }

        try self.events.recordDiagnostic(
            segmentID: blockedSegment,
            source: .audio,
            reason: "audio_writer_failed",
            captureAt: self.now,
            now: self.now
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blocked.path)
        XCTAssertEqual(try Data(contentsOf: blocked), blockedBytes)
        let aside = self.events.rootURL.appendingPathComponent("aside", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
        // This file is not a record. A later read would set it aside, so remove it before the next write.
        try FileManager.default.removeItem(at: blocked)

        let segmentID = UUID()
        let id = JournalEventStore.diagnosticID(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_writer_failed",
            writerFault: false
        )
        let file = self.diagnosticFile(id: id)
        let garbage = Data("{".utf8)
        try garbage.write(to: file)
        try self.events.recordDiagnostic(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_writer_failed",
            captureAt: self.now,
            now: self.now
        )

        let asideFiles = try FileManager.default.contentsOfDirectory(at: aside, includingPropertiesForKeys: nil)
        XCTAssertEqual(asideFiles.count, 1)
        XCTAssertEqual(try Data(contentsOf: asideFiles[0]), garbage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotEqual(file.standardizedFileURL, asideFiles[0].standardizedFileURL)
        guard case .events(let rows) = self.events.readEvents() else {
            return XCTFail("journal events unreadable")
        }
        let row = try XCTUnwrap(rows.first { $0.id == id })
        XCTAssertEqual(row.kind, .diagnostic)
        XCTAssertEqual(row.count, 1)
        XCTAssertEqual(row.reason, "audio_writer_failed")
    }

    func testDiagnosticSectionScansOnceEvictsExpiredAndOverflowAndExcludesThemFromOutput() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_780_480_800)
        let expiredAt = try XCTUnwrap(calendar.date(byAdding: .day, value: -31, to: now))
        let recentBase = try XCTUnwrap(calendar.date(byAdding: .day, value: -10, to: now))
        let root = self.events.rootURL
        let staging = JournalEventStore(rootURL: root, lossCap: 20, diagnosticCap: 20)

        try staging.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_expired_export",
            captureAt: nil,
            now: expiredAt,
            calendar: calendar
        )
        try staging.recordLoss(
            segmentID: UUID(),
            source: .audio,
            reason: "loss_expired_export",
            captureAt: expiredAt,
            now: expiredAt,
            calendar: calendar
        )
        for index in 0..<5 {
            try staging.recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_recent_export_\(index)",
                captureAt: nil,
                now: recentBase.addingTimeInterval(TimeInterval(index)),
                calendar: calendar
            )
        }
        for index in 0..<4 {
            try staging.recordLoss(
                segmentID: UUID(),
                source: .audio,
                reason: "loss_recent_export_\(index)",
                captureAt: recentBase.addingTimeInterval(TimeInterval(index)),
                now: recentBase.addingTimeInterval(TimeInterval(index)),
                calendar: calendar
            )
        }

        guard case .events(let beforeRows) = staging.readEvents() else {
            return XCTFail("journal events unreadable")
        }
        XCTAssertEqual(beforeRows.count, 11)

        // Single-pass diagnosticSection reads losses/ + diagnostics/ once (directoryReadCount delta == 1).
        let capped = JournalEventStore(rootURL: root, lossCap: 2, diagnosticCap: 3)
        let readsBefore = JournalEventStore.directoryReadCount(for: root)
        let section = capped.diagnosticSection(now: now, calendar: calendar)
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBefore, 1)

        XCTAssertFalse(section.contains("observer_expired_export"), section)
        XCTAssertFalse(section.contains("loss_expired_export"), section)
        XCTAssertFalse(section.contains("observer_recent_export_0"), section)
        XCTAssertFalse(section.contains("observer_recent_export_1"), section)
        XCTAssertFalse(section.contains("loss_recent_export_0"), section)
        XCTAssertFalse(section.contains("loss_recent_export_1"), section)

        XCTAssertTrue(section.contains("observer_recent_export_2"), section)
        XCTAssertTrue(section.contains("observer_recent_export_3"), section)
        XCTAssertTrue(section.contains("observer_recent_export_4"), section)
        XCTAssertTrue(section.contains("loss_recent_export_2"), section)
        XCTAssertTrue(section.contains("loss_recent_export_3"), section)

        guard case .events(let afterRows) = capped.readEvents() else {
            return XCTFail("journal events unreadable")
        }
        let survivingDiagnostics = afterRows.filter { $0.kind == .diagnostic || $0.kind == .legacy }
        let survivingLosses = afterRows.filter { $0.kind == .loss }
        XCTAssertEqual(Set(survivingDiagnostics.map(\.reason)), [
            "observer_recent_export_2",
            "observer_recent_export_3",
            "observer_recent_export_4",
        ])
        XCTAssertEqual(Set(survivingLosses.map(\.reason)), [
            "loss_recent_export_2",
            "loss_recent_export_3",
        ])

        // Because diagnosticSection evicted expired/overflow rows (mutating both directories),
        // the gate cache stays unset until the next clean scan re-warms it.
        XCTAssertFalse(JournalEventStore.hasCachedPruneState(for: root))
        let readsBeforeWarm = JournalEventStore.directoryReadCount(for: root)
        try capped.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_recent_export_4",
            captureAt: nil,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeWarm, 1)
        XCTAssertTrue(JournalEventStore.hasCachedPruneState(for: root))

        let readsBeforeRepeat = JournalEventStore.directoryReadCount(for: root)
        try capped.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_recent_export_4",
            captureAt: nil,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeRepeat, 0)
    }

    func testDiagnosticSectionReturnsUnreadableLineAndClearsCacheWhenDirectoryIsUnreadable() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_780_480_800)
        let root = self.events.rootURL

        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_cached_before_unreadable",
            captureAt: nil,
            now: now,
            calendar: calendar
        )
        XCTAssertTrue(JournalEventStore.hasCachedPruneState(for: root))

        // Placing a regular file at losses/ makes directory enumeration fail with .unreadable.
        let lossesBlocker = root.appendingPathComponent("losses", isDirectory: false)
        try Data().write(to: lossesBlocker)

        let readsBefore = JournalEventStore.directoryReadCount(for: root)
        let section = self.events.diagnosticSection(now: now, calendar: calendar)
        XCTAssertEqual(section, JournalEventStore.unreadableLine)
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBefore, 1)
        XCTAssertFalse(JournalEventStore.hasCachedPruneState(for: root))

        // Removing the blocker returns losses/ to .missing while diagnostics/ is unchanged;
        // the next repeat increment must still scan because the cache was cleared on unreadable.
        try FileManager.default.removeItem(at: lossesBlocker)
        let readsAfterUnblock = JournalEventStore.directoryReadCount(for: root)
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_cached_before_unreadable",
            captureAt: nil,
            now: now.addingTimeInterval(5),
            calendar: calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsAfterUnblock, 1)
        XCTAssertTrue(JournalEventStore.hasCachedPruneState(for: root))
    }

    private func diagnosticFile(id: String) -> URL {
        self.events.rootURL
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent("\(JournalEventStore.fileName(for: id)).json")
    }
}
