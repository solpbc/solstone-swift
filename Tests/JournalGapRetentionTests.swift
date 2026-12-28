// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

/// Old rows leave and caps evict the oldest strictly.
@MainActor
final class JournalGapRetentionTests: XCTestCase {
    private var tempDirectory: URL!
    private var store: MobileSegmentStore!
    private var events: JournalEventStore!
    private var segmentDirectory: URL!
    private var cachesMarker: URL!
    private var calendar: Calendar!

    override func setUp() async throws {
        try await super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JournalGapRetention-\(UUID().uuidString)", isDirectory: true)
        let mobile = self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true)
        self.store = MobileSegmentStore(rootURL: mobile)
        self.segmentDirectory = mobile.appendingPathComponent("active", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.events = JournalEventStore(rootURL: JournalEventStore.directory(besideMobileSegmentRoot: mobile))
        self.calendar = Calendar(identifier: .gregorian)
        self.calendar.timeZone = TimeZone(identifier: "UTC")!
        try FileManager.default.createDirectory(at: self.segmentDirectory, withIntermediateDirectories: true)
        try Data("segment".utf8).write(to: self.segmentDirectory.appendingPathComponent("audio.m4a"))
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.cachesMarker = caches.appendingPathComponent("journal-gap-retention-\(UUID().uuidString).marker")
        try Data("caches".utf8).write(to: self.cachesMarker)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        if let cachesMarker = self.cachesMarker {
            try? FileManager.default.removeItem(at: cachesMarker)
        }
        self.store = nil
        self.events = nil
        self.segmentDirectory = nil
        self.cachesMarker = nil
        self.calendar = nil
        self.tempDirectory = nil
        try await super.tearDown()
    }

    func testRowsOlderThanThirtyDaysLeave() throws {
        let now = Date()
        let expired = try XCTUnwrap(self.calendar.date(byAdding: .day, value: -31, to: now))
        let kept = try XCTUnwrap(self.calendar.date(byAdding: .day, value: -29, to: now))
        let expiredID = UUID()
        let keptID = UUID()
        try self.events.recordLoss(segmentID: expiredID, source: .audio, reason: "audio_capture_unfinished", captureAt: expired, now: expired, calendar: self.calendar)
        try self.events.recordLoss(segmentID: keptID, source: .audio, reason: "audio_capture_unfinished", captureAt: kept, now: kept, calendar: self.calendar)
        self.events.prune(now: now, calendar: self.calendar)
        let rows = try self.losses()
        XCTAssertFalse(rows.contains { $0.segmentID == expiredID.uuidString })
        XCTAssertTrue(rows.contains { $0.segmentID == keptID.uuidString })
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.segmentDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.cachesMarker.path))
    }

    func testCapsStrictlyDropTheOldestRecentLossesAndDiagnostics() throws {
        XCTAssertEqual(JournalEventStore.lossCap, 500)
        XCTAssertEqual(JournalEventStore.diagnosticCap, 1000)
        let staging = JournalEventStore(rootURL: self.events.rootURL, lossCap: 32, diagnosticCap: 32)
        let capped = JournalEventStore(rootURL: self.events.rootURL, lossCap: 8, diagnosticCap: 8)
        let dayStart = self.calendar.startOfDay(for: Date())
        let now = dayStart.addingTimeInterval(12 * 3600)
        var oldestLossID: String?
        var newestLossID: String?
        for index in 0..<(capped.lossCap + 1) {
            let segmentID = UUID()
            let found = dayStart.addingTimeInterval(TimeInterval(index + 1))
            try staging.recordLoss(
                segmentID: segmentID,
                source: .audio,
                reason: "audio_capture_unfinished",
                captureAt: found,
                now: found,
                calendar: self.calendar
            )
            let id = JournalEventStore.lossID(segmentID: segmentID, source: .audio)
            if oldestLossID == nil { oldestLossID = id }
            newestLossID = id
        }
        XCTAssertEqual(try self.losses().count, capped.lossCap + 1)
        capped.prune(now: now, calendar: self.calendar)
        let rows = try self.losses()
        XCTAssertEqual(rows.count, capped.lossCap)
        XCTAssertFalse(rows.contains { $0.id == oldestLossID })
        XCTAssertTrue(rows.contains { $0.id == newestLossID })

        let outside = try XCTUnwrap(self.calendar.date(byAdding: .day, value: -10, to: now))
        for index in 0..<(capped.diagnosticCap + 1) {
            try staging.recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_tap_write_stall_\(index)",
                captureAt: nil,
                now: outside.addingTimeInterval(TimeInterval(index)),
                calendar: self.calendar
            )
        }
        XCTAssertEqual(try self.diagnostics().count, capped.diagnosticCap + 1)
        capped.prune(now: now, calendar: self.calendar)
        let diagnostics = try self.diagnostics()
        XCTAssertEqual(diagnostics.count, capped.diagnosticCap)
        XCTAssertFalse(diagnostics.contains { $0.reason == "observer_tap_write_stall_0" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.segmentDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.cachesMarker.path))
    }

    func testDiagnosticCapEvictsByLastOccurrence() throws {
        let capped = JournalEventStore(rootURL: self.events.rootURL, lossCap: 8, diagnosticCap: 8)
        let now = Date()
        let earliest = try XCTUnwrap(self.calendar.date(byAdding: .day, value: -20, to: now))
        let middle = try XCTUnwrap(self.calendar.date(byAdding: .day, value: -10, to: now))
        try capped.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_keep_recent",
            captureAt: nil,
            now: earliest,
            calendar: self.calendar
        )
        try capped.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_keep_recent",
            captureAt: nil,
            now: now,
            calendar: self.calendar
        )
        for index in 0..<capped.diagnosticCap {
            try capped.recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_stall_\(index)",
                captureAt: nil,
                now: middle.addingTimeInterval(TimeInterval(index)),
                calendar: self.calendar
            )
        }
        capped.prune(now: now, calendar: self.calendar)
        let diagnostics = try self.diagnostics()
        XCTAssertEqual(diagnostics.count, capped.diagnosticCap)
        XCTAssertTrue(diagnostics.contains { $0.reason == "observer_keep_recent" })
        XCTAssertFalse(diagnostics.contains { $0.reason == "observer_stall_0" })
        let kept = try XCTUnwrap(diagnostics.first { $0.reason == "observer_keep_recent" })
        XCTAssertLessThan(kept.foundAt, middle)
        XCTAssertGreaterThanOrEqual(kept.lastAt.timeIntervalSince(now), -1)
    }

    func testBeganAndEndedCollapseAndTheWriterFaultRemains() throws {
        let now = Date()
        let segmentID = UUID()
        for _ in 0..<4 {
            try self.events.recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_interruption_began",
                captureAt: nil,
                now: now,
                calendar: self.calendar
            )
            try self.events.recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_interruption_ended",
                captureAt: nil,
                now: now,
                detail: JournalEventDetail(interruptionDuration: 2),
                calendar: self.calendar
            )
        }
        try self.events.recordDiagnostic(
            segmentID: segmentID,
            source: .audio,
            reason: "audio_writer_failed",
            captureAt: nil,
            now: now,
            writerFault: true,
            calendar: self.calendar
        )
        self.events.prune(now: now, calendar: self.calendar)
        let rows = try self.diagnostics()
        XCTAssertEqual(rows.count, 3)
        let began = try XCTUnwrap(rows.first { $0.reason == "observer_interruption_began" })
        let ended = try XCTUnwrap(rows.first { $0.reason == "observer_interruption_ended" })
        let fault = try XCTUnwrap(rows.first { $0.id.hasSuffix("-fault") })
        XCTAssertEqual(began.count, 4)
        XCTAssertEqual(ended.count, 4)
        XCTAssertEqual(ended.detail?.interruptionDuration, 8)
        XCTAssertEqual(fault.count, 1)
        XCTAssertEqual(fault.reason, "audio_writer_failed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.segmentDirectory.appendingPathComponent("audio.m4a").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.cachesMarker.path))
    }

    func testCollapsedDiagnosticStaysUntilItsLastOccurrence() throws {
        let now = Date()
        let first = try XCTUnwrap(self.calendar.date(byAdding: .day, value: -40, to: now))
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_tap_write_stall",
            captureAt: nil,
            now: first,
            calendar: self.calendar
        )
        try self.events.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_tap_write_stall",
            captureAt: nil,
            now: now,
            calendar: self.calendar
        )
        self.events.prune(now: now, calendar: self.calendar)
        let rows = try self.diagnostics()
        let row = try XCTUnwrap(rows.first { $0.reason == "observer_tap_write_stall" })
        XCTAssertEqual(row.count, 2)
        let cutoff = try XCTUnwrap(self.calendar.date(byAdding: .day, value: -30, to: now))
        XCTAssertLessThan(row.foundAt, cutoff)
        XCTAssertGreaterThanOrEqual(row.lastAt.timeIntervalSince(now), -1)
    }

    func testRefreshLeavesAnExpiredDiagnosticUntilResume() async throws {
        let clock = MockObserverClock(now: Date(timeIntervalSince1970: 1_793_199_600))
        let uploader = MobileSegmentUploader(store: self.store, clock: clock)
        let expired = clock.now().addingTimeInterval(-40 * 24 * 60 * 60)
        try uploader.journalEvents.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_expired_row",
            captureAt: nil,
            now: expired
        )
        let id = JournalEventStore.diagnosticID(
            segmentID: nil,
            source: .audio,
            reason: "observer_expired_row",
            writerFault: false
        )
        for _ in 0..<4 {
            await uploader.refreshCountsAsync()
            guard case .events(let rows) = uploader.journalEvents.readEvents() else {
                return XCTFail("journal events unreadable")
            }
            XCTAssertTrue(rows.contains { $0.id == id })
        }
        await uploader.resumeFromDisk()
        guard case .events(let rows) = uploader.journalEvents.readEvents() else {
            return XCTFail("journal events unreadable")
        }
        XCTAssertFalse(rows.contains { $0.id == id })
    }

    private func losses() throws -> [JournalEventRecord] {
        try self.rows().filter { $0.kind == .loss }
    }

    private func diagnostics() throws -> [JournalEventRecord] {
        try self.rows().filter { $0.kind == .diagnostic || $0.kind == .legacy }
    }

    private func rows() throws -> [JournalEventRecord] {
        guard case .events(let rows) = self.events.readEvents() else {
            XCTFail("journal events unreadable")
            return []
        }
        return rows
    }
}
