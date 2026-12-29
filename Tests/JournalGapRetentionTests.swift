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

    func testRepeatIncrementsAtExactCapViaFreshStoresSkipDirectoryScans() throws {
        let root = self.events.rootURL
        let base = Date(timeIntervalSince1970: 1_780_480_800)
        let cap = 8
        for index in 0..<cap {
            try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_exact_cap_\(index)",
                captureAt: nil,
                now: base.addingTimeInterval(TimeInterval(index)),
                calendar: self.calendar
            )
        }
        XCTAssertTrue(JournalEventStore.hasCachedPruneState(for: root))

        // Each directory scan (`losses/` + `diagnostics/`) increments directoryReadCount by 1.
        let readsBefore = JournalEventStore.directoryReadCount(for: root)
        for step in 1...10 {
            let freshStore = JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap)
            try freshStore.recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_exact_cap_3",
                captureAt: nil,
                now: base.addingTimeInterval(TimeInterval(cap + step)),
                detail: JournalEventDetail(interruptionDuration: 1),
                calendar: self.calendar
            )
        }
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBefore, 0)
        XCTAssertTrue(JournalEventStore.hasCachedPruneState(for: root))

        let diagnostics = try self.diagnostics()
        XCTAssertEqual(diagnostics.count, cap)
        let repeated = try XCTUnwrap(diagnostics.first { $0.reason == "observer_exact_cap_3" })
        XCTAssertEqual(repeated.count, 11)
        XCTAssertEqual(repeated.detail?.interruptionDuration, 10)
        XCTAssertEqual(repeated.lastAt, base.addingTimeInterval(TimeInterval(cap + 10)))
    }

    func testNewDistinctDiagnosticAtExactCapTriggersPruneAndEvictsOldest() throws {
        let root = self.events.rootURL
        let base = Date(timeIntervalSince1970: 1_780_480_800)
        let cap = 8
        for index in 0..<cap {
            try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_cap_fill_\(index)",
                captureAt: nil,
                now: base.addingTimeInterval(TimeInterval(index)),
                calendar: self.calendar
            )
        }

        let readsBeforeRepeat = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_cap_fill_7",
            captureAt: nil,
            now: base.addingTimeInterval(20),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeRepeat, 0)

        let readsBeforeNew = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_cap_overflow",
            captureAt: nil,
            now: base.addingTimeInterval(100),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeNew, 1)

        let diagnostics = try self.diagnostics()
        XCTAssertEqual(diagnostics.count, cap)
        XCTAssertFalse(diagnostics.contains { $0.reason == "observer_cap_fill_0" })
        XCTAssertTrue(diagnostics.contains { $0.reason == "observer_cap_overflow" })
    }

    func testLowerCapStoreSharingRootTriggersPruneAndEnforcesLowerCap() throws {
        let root = self.events.rootURL
        let base = Date(timeIntervalSince1970: 1_780_480_800)
        for index in 0..<8 {
            try JournalEventStore(rootURL: root, lossCap: 8, diagnosticCap: 8).recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_shared_cap_\(index)",
                captureAt: nil,
                now: base.addingTimeInterval(TimeInterval(index)),
                calendar: self.calendar
            )
        }

        let readsBeforeSameCap = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: 8, diagnosticCap: 8).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_shared_cap_7",
            captureAt: nil,
            now: base.addingTimeInterval(10),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeSameCap, 0)

        let tighterDiagnostics = JournalEventStore(rootURL: root, lossCap: 8, diagnosticCap: 4)
        let readsBeforeLowerDiagCap = JournalEventStore.directoryReadCount(for: root)
        try tighterDiagnostics.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_shared_cap_7",
            captureAt: nil,
            now: base.addingTimeInterval(20),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeLowerDiagCap, 1)

        let diagnostics = try self.diagnostics()
        XCTAssertEqual(diagnostics.count, 4)
        for index in 0..<4 {
            XCTAssertFalse(diagnostics.contains { $0.reason == "observer_shared_cap_\(index)" })
        }
        for index in 4..<8 {
            XCTAssertTrue(diagnostics.contains { $0.reason == "observer_shared_cap_\(index)" })
        }
        let seventh = try XCTUnwrap(diagnostics.first { $0.reason == "observer_shared_cap_7" })
        XCTAssertEqual(seventh.count, 3)

        // Verify lower lossCap on a shared-root store also invalidates the cache on repeat diagnostics.
        for index in 0..<4 {
            try JournalEventStore(rootURL: root, lossCap: 4, diagnosticCap: 4).recordLoss(
                segmentID: UUID(),
                source: .audio,
                reason: "loss_shared_cap_\(index)",
                captureAt: base.addingTimeInterval(TimeInterval(30 + index)),
                now: base.addingTimeInterval(TimeInterval(30 + index)),
                calendar: self.calendar
            )
        }
        let readsBeforeSameLossCap = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: 4, diagnosticCap: 4).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_shared_cap_7",
            captureAt: nil,
            now: base.addingTimeInterval(40),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeSameLossCap, 0)

        let tighterLosses = JournalEventStore(rootURL: root, lossCap: 2, diagnosticCap: 4)
        let readsBeforeLowerLossCap = JournalEventStore.directoryReadCount(for: root)
        try tighterLosses.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_shared_cap_7",
            captureAt: nil,
            now: base.addingTimeInterval(50),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeLowerLossCap, 1)
        let survivingLosses = try self.losses()
        XCTAssertEqual(survivingLosses.count, 2)
        XCTAssertEqual(Set(survivingLosses.map(\.reason)), ["loss_shared_cap_2", "loss_shared_cap_3"])
    }

    func testExternalFileInDiagnosticsOrLossesInvalidatesPruneCache() throws {
        let root = self.events.rootURL
        let base = Date(timeIntervalSince1970: 1_780_480_800)
        let cap = 4
        for index in 0..<cap {
            try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_ext_base_\(index)",
                captureAt: nil,
                now: base.addingTimeInterval(TimeInterval(index)),
                calendar: self.calendar
            )
        }

        let readsBeforeControl = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_ext_base_3",
            captureAt: nil,
            now: base.addingTimeInterval(5),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeControl, 0)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        // External file added directly into diagnostics/ must invalidate cache and trigger prune.
        let externalDiagID = JournalEventStore.diagnosticID(
            segmentID: nil,
            source: .screencast,
            reason: "screencast_external_row",
            writerFault: false
        )
        let externalDiag = JournalEventRecord(
            id: externalDiagID,
            kind: .diagnostic,
            source: .screencast,
            reason: "screencast_external_row",
            segmentID: nil,
            foundAt: base.addingTimeInterval(10),
            lastAt: base.addingTimeInterval(10),
            captureAt: nil,
            count: 1,
            detail: nil
        )
        let externalDiagURL = root
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent("\(JournalEventStore.fileName(for: externalDiagID)).json", isDirectory: false)
        try encoder.encode(externalDiag).write(to: externalDiagURL)

        let readsBeforeDiag = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_ext_base_3",
            captureAt: nil,
            now: base.addingTimeInterval(11),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeDiag, 1)

        let diagnostics = try self.diagnostics()
        XCTAssertEqual(diagnostics.count, cap)
        XCTAssertFalse(diagnostics.contains { $0.reason == "observer_ext_base_0" })
        XCTAssertTrue(diagnostics.contains { $0.reason == "screencast_external_row" })

        // The evicting prune mutated diagnostics/, leaving cache unset; one clean repeat re-warms it.
        XCTAssertFalse(JournalEventStore.hasCachedPruneState(for: root))
        let readsBeforeRewarm = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_ext_base_3",
            captureAt: nil,
            now: base.addingTimeInterval(12),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeRewarm, 1)
        XCTAssertTrue(JournalEventStore.hasCachedPruneState(for: root))

        // Cache is warm again; verify a repeat increment skips scanning before testing losses/.
        let readsBeforeSecondControl = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_ext_base_3",
            captureAt: nil,
            now: base.addingTimeInterval(12.5),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeSecondControl, 0)

        // External file added directly into losses/ must also invalidate cache and trigger prune.
        let lossesDir = root.appendingPathComponent("losses", isDirectory: true)
        try FileManager.default.createDirectory(at: lossesDir, withIntermediateDirectories: true)
        let expiredLossAt = try XCTUnwrap(self.calendar.date(byAdding: .day, value: -35, to: base))
        let externalLossSegment = UUID()
        let externalLossID = JournalEventStore.lossID(segmentID: externalLossSegment, source: .audio)
        let externalLoss = JournalEventRecord(
            id: externalLossID,
            kind: .loss,
            source: .audio,
            reason: "audio_external_expired_loss",
            segmentID: externalLossSegment.uuidString,
            foundAt: expiredLossAt,
            lastAt: expiredLossAt,
            captureAt: expiredLossAt,
            count: 1,
            detail: nil
        )
        let externalLossURL = lossesDir.appendingPathComponent(
            "\(JournalEventStore.fileName(for: externalLossID)).json",
            isDirectory: false
        )
        try encoder.encode(externalLoss).write(to: externalLossURL)

        let readsBeforeLoss = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_ext_base_3",
            captureAt: nil,
            now: base.addingTimeInterval(13),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeLoss, 1)
        XCTAssertTrue(try self.losses().isEmpty)
    }

    func testAdvancingNowPastRetentionIncludingDSTBoundaryInvalidatesPruneCache() throws {
        var dstCalendar = Calendar(identifier: .gregorian)
        dstCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))
        let root = self.events.rootURL
        let store = JournalEventStore(rootURL: root, lossCap: 8, diagnosticCap: 8)

        // Spans spring-forward (2026-03-08 in America/Denver), where 30 calendar days is 29d 23h.
        let oldestTime = try XCTUnwrap(dstCalendar.date(from: DateComponents(
            year: 2026, month: 2, day: 15, hour: 12, minute: 0, second: 0
        )))
        let newerTime = try XCTUnwrap(dstCalendar.date(byAdding: .day, value: 5, to: oldestTime))
        try store.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_dst_expiring",
            captureAt: nil,
            now: oldestTime,
            calendar: dstCalendar
        )
        try store.recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_dst_staying",
            captureAt: nil,
            now: newerTime,
            calendar: dstCalendar
        )

        // Exactly 30 calendar days after oldestTime is still within retention (ageCutoff == oldestTime).
        let atThirtyDays = try XCTUnwrap(dstCalendar.date(byAdding: .day, value: 30, to: oldestTime))
        XCTAssertLessThan(atThirtyDays.timeIntervalSince(oldestTime), 30 * 24 * 60 * 60)

        let readsAtBoundary = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: 8, diagnosticCap: 8).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_dst_staying",
            captureAt: nil,
            now: atThirtyDays,
            calendar: dstCalendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsAtBoundary, 0)

        // One second past the 30-calendar-day DST boundary is still shorter than 30 * 86,400 seconds,
        // yet must invalidate the cache, trigger prune, and remove the expired row.
        let pastThirtyDays = atThirtyDays.addingTimeInterval(1)
        XCTAssertLessThan(pastThirtyDays.timeIntervalSince(oldestTime), 30 * 24 * 60 * 60)

        let readsPastBoundary = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: 8, diagnosticCap: 8).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_dst_staying",
            captureAt: nil,
            now: pastThirtyDays,
            calendar: dstCalendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsPastBoundary, 1)

        let remaining = try self.diagnostics()
        XCTAssertFalse(remaining.contains { $0.reason == "observer_dst_expiring" })
        let staying = try XCTUnwrap(remaining.first { $0.reason == "observer_dst_staying" })
        XCTAssertEqual(staying.count, 3)
    }

    func testMutatingPruneLeavesPruneCacheUnsetUntilCleanScanRewarmsIt() throws {
        let root = self.events.rootURL
        let base = Date(timeIntervalSince1970: 1_780_480_800)
        let cap = 4
        for index in 0..<cap {
            try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
                segmentID: nil,
                source: .audio,
                reason: "observer_mut_cap_\(index)",
                captureAt: nil,
                now: base.addingTimeInterval(TimeInterval(index)),
                calendar: self.calendar
            )
        }
        XCTAssertTrue(JournalEventStore.hasCachedPruneState(for: root))

        // Writing a 5th distinct diagnostic triggers overflow eviction (mutating diagnostics/),
        // which must leave pruneState unset rather than caching a post-mutation DirStat.
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_mut_overflow",
            captureAt: nil,
            now: base.addingTimeInterval(20),
            calendar: self.calendar
        )
        XCTAssertFalse(JournalEventStore.hasCachedPruneState(for: root))

        // The next repeat runs one clean scan (0 deletions -> preStat == postStat), re-warming the cache.
        let readsBeforeWarm = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_mut_overflow",
            captureAt: nil,
            now: base.addingTimeInterval(21),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsBeforeWarm, 1)
        XCTAssertTrue(JournalEventStore.hasCachedPruneState(for: root))

        // Subsequent repeats skip directory scans again.
        let readsAfterWarm = JournalEventStore.directoryReadCount(for: root)
        try JournalEventStore(rootURL: root, lossCap: cap, diagnosticCap: cap).recordDiagnostic(
            segmentID: nil,
            source: .audio,
            reason: "observer_mut_overflow",
            captureAt: nil,
            now: base.addingTimeInterval(22),
            calendar: self.calendar
        )
        XCTAssertEqual(JournalEventStore.directoryReadCount(for: root) - readsAfterWarm, 0)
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
