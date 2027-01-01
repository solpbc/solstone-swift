// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Darwin
import Foundation
import os
import XCTest

private final class AppGroupMirrorDateSource: @unchecked Sendable {
    var value: Date

    init(_ value: Date) {
        self.value = value
    }
}

private struct LegacyAppGroupMirrorSnapshot: Codable {
    let schemaVersion: Int
    let writtenAt: Date
    let pairing: AppGroupMirror.PairingSnapshot
    let session: AppGroupMirror.SessionState
    let sourceStates: [SourceKind: SourceState]
    let backlogCount: Int
}

private struct PreUpgradeAppGroupMirrorSnapshot: Codable {
    let schemaVersion: Int
    let writtenAt: Date
    let pairing: AppGroupMirror.PairingSnapshot
    let microphonePermission: AppGroupMirror.MicrophonePermissionSnapshot?
    let session: AppGroupMirror.SessionState
    let sourceStates: [SourceKind: SourceState]
    let backlogCount: Int
}

nonisolated final class AppGroupMirrorTests: XCTestCase {
    private var rootURL: URL!

    override func setUp() {
        super.setUp()
        self.rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppGroupMirrorTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.rootURL)
        self.rootURL = nil
        super.tearDown()
    }

    @MainActor
    func testContainerUnavailableReturnsUnknownSnapshot() {
        let mirror = AppGroupMirror(rootURLProvider: {
            throw AppGroupContainerError.unavailable(identifier: "test")
        })

        XCTAssertNil(mirror.snapshot())
        guard case .failure(.containerUnavailable) = mirror.writePairing(journalName: "sol") else {
            return XCTFail("expected unavailable container failure")
        }
    }

    @MainActor
    func testPairingReloadsOnlyOnSuccessfulTransitionsEvenAcrossLaunches() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let clock = AppGroupMirrorDateSource(now)
        let reloads = OSAllocatedUnfairLock(initialState: 0)
        let mirror = self.makeMirror(dateSource: clock, reloadTimelines: { reloads.withLock { $0 += 1 } })
        self.assertSuccess(mirror.writePairing(journalName: "mark", identity: "a"))
        XCTAssertEqual(reloads.withLock { $0 }, 1)
        let pairing = try XCTUnwrap(mirror.snapshot()?.pairing)
        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: pairing, microphonePermission: .granted, session: .live(mode: .meeting, startedAt: now),
            sourceStates: [.observer: .active], backlogCount: 7, awaitingMarkConfirmation: false
        ))
        clock.value = now.addingTimeInterval(59)
        self.assertSuccess(mirror.writePairing(journalName: nil, identity: "a"))
        XCTAssertEqual(mirror.snapshot()?.pairing.journalName, "mark")
        clock.value = now.addingTimeInterval(61)
        self.assertSuccess(mirror.writePairing(journalName: nil, identity: "a"))
        XCTAssertEqual(mirror.latestStoredSnapshot()?.isFresh, false)
        XCTAssertEqual(reloads.withLock { $0 }, 2)
        self.assertSuccess(mirror.writePairing(journalName: nil, identity: "b"))
        let replacement = try XCTUnwrap(mirror.snapshot())
        XCTAssertEqual(replacement.session, .notLive)
        XCTAssertNil(replacement.pairing.journalName)
        XCTAssertFalse(replacement.backlogKnown)
        XCTAssertEqual(replacement.backlogCount, 0)
        XCTAssertEqual(reloads.withLock { $0 }, 3)
        self.assertSuccess(mirror.writeUnpaired(pendingKeyedMark: true))
        self.assertSuccess(mirror.writeUnpaired(pendingKeyedMark: true))
        self.assertSuccess(mirror.clearPairing())
        self.assertSuccess(mirror.clearPairing())
        XCTAssertEqual(reloads.withLock { $0 }, 5)
        let failed = AppGroupMirror(
            rootURLProvider: { throw AppGroupMirror.StorageError.containerUnavailable },
            reloadTimelines: { XCTFail("failed write requested a reload") }
        )
        guard case .failure = failed.writePairing(journalName: nil, identity: "a") else {
            return XCTFail("expected a failed write")
        }
    }

    @MainActor
    func testPairingWriteAndClearRemainEndToEnd() {
        let mirror = self.makeMirror()

        self.assertSuccess(mirror.writePairing(journalName: "sol"))
        XCTAssertEqual(
            mirror.snapshot()?.pairing,
            AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true)
        )

        self.assertSuccess(mirror.clearPairing())
        XCTAssertEqual(
            mirror.snapshot()?.pairing,
            AppGroupMirror.PairingSnapshot(journalName: nil, isPaired: false)
        )
    }

    @MainActor
    func testSnapshotReturnsNilForAbsentMalformedAndStaleFiles() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: dateSource)
        let snapshotURL = self.snapshotURL

        XCTAssertNil(mirror.snapshot())

        try Data("not json".utf8).write(to: snapshotURL)
        XCTAssertNil(mirror.snapshot())

        let stale = self.snapshot(writtenAt: now.addingTimeInterval(-61))
        try JSONEncoder().encode(stale).write(to: snapshotURL)
        XCTAssertNil(mirror.snapshot())
    }

    @MainActor
    func testWidgetKeepsTheCountThroughRelaunchButExpiresEveryLiveIndicator() async throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let clock = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: clock)
        let pairing = AppGroupMirror.PairingSnapshot(journalName: "mark", isPaired: true, identity: "a")
        self.assertSuccess(writeObserverWidgetSnapshot(
            mirror: mirror, pairing: pairing, microphonePermission: .granted,
            session: .live(mode: .meeting, startedAt: now),
            sourceStates: [.observer: .active, .location: .active, .screencast: .active],
            backlogCount: 12, awaitingMarkConfirmation: false, backlogKnown: false
        ))
        clock.value = now.addingTimeInterval(25)
        self.assertSuccess(await mirror.refreshLiveHeartbeatOffMain())
        clock.value = now.addingTimeInterval(85)
        XCTAssertEqual(mirror.widgetSnapshot()?.sourceStates[.observer], .active)
        clock.value = now.addingTimeInterval(86)
        self.assertSuccess(mirror.writePairing(journalName: nil, identity: "a"))
        XCTAssertNil(mirror.snapshot())
        let widget = try XCTUnwrap(mirror.widgetSnapshot())
        XCTAssertEqual(widget.pairing, pairing)
        XCTAssertEqual(widget.session, .notLive)
        XCTAssertTrue(widget.sourceStates.isEmpty)
        XCTAssertEqual(widget.countedAt, now)
        let expected = ObserverStatusPresentation.waiting(count: 12, minimum: true)
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: widget, sourceKind: .observer), expected)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: widget), expected)
        XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: widget), expected)
        clock.value = now.addingTimeInterval(86_400)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: mirror.widgetSnapshot()), expected)
        clock.value = now.addingTimeInterval(86_401)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: mirror.widgetSnapshot()), .unavailable)
        self.assertSuccess(mirror.clearPairing())
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: mirror.widgetSnapshot(), sourceKind: .observer), .notPaired)
    }

    @MainActor
    func testReturnRefreshesAnUnchangedOldCountButSkipsAFreshOne() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let clock = AppGroupMirrorDateSource(now)
        let reloads = OSAllocatedUnfairLock(initialState: 0)
        let mirror = self.makeMirror(dateSource: clock, reloadTimelines: { reloads.withLock { $0 += 1 } })
        for age in [0, 45, 61] {
            clock.value = now.addingTimeInterval(Double(age))
            self.assertSuccess(writeObserverWidgetSnapshot(
                mirror: mirror, pairing: self.pairedPairing, microphonePermission: .granted, session: .notLive,
                sourceStates: [.observer: .off], backlogCount: 0, awaitingMarkConfirmation: false,
                returningToApp: age != 0
            ))
            XCTAssertEqual(mirror.widgetSnapshot()?.countedAt, age == 61 ? clock.value : now)
            XCTAssertEqual(reloads.withLock { $0 }, age == 61 ? 2 : 1)
        }
    }

    @MainActor
    func testOnlyHomeCanPublishAMinimumEvenWithinOneHeartbeat() throws {
        let mirror = self.makeMirror()
        for count in [0, 1, 12] {
            for home in [true, false, true] {
                if home {
                    self.assertSuccess(writeObserverWidgetSnapshot(
                        mirror: mirror, pairing: self.pairedPairing, microphonePermission: .granted,
                        session: .notLive, sourceStates: [.observer: .active], backlogCount: count,
                        awaitingMarkConfirmation: false, backlogKnown: false
                    ))
                } else {
                    self.assertSuccess(mirror.updateSessionAndSources(
                        pairing: self.pairedPairing, microphonePermission: .granted,
                        session: .notLive, sourceStates: [.observer: .active], backlogCount: count,
                        awaitingMarkConfirmation: false, backlogKnown: false
                    ))
                }
                var stored = try XCTUnwrap(mirror.snapshot())
                let minimum = home && count > 0
                let expected: ObserverStatusPresentation = minimum ? .waiting(count: count, minimum: true) : .unavailable
                XCTAssertEqual(ObserverStatusPresentations.small(snapshot: stored, sourceKind: .observer), expected)
                XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: stored), expected)
                XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: stored), expected)
                XCTAssertEqual(expected.countText, minimum ? "\(count)+" : nil)
                XCTAssertEqual(expected.spokenCount, minimum ? AppStrings.ios_home_waitingtosyncatleast(count) : nil)
                stored.awaitingMarkConfirmation = true
                XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: stored),
                               minimum ? .awaitingMarkConfirmation(count: count, minimum: true) : .unavailable)
            }
        }
    }

    @MainActor
    func testPendingFolderKeepsKnownZeroWithoutClaimingCaughtUp() throws {
        let mirror = self.makeMirror()
        for pending in [false, true, false] {
            self.assertSuccess(mirror.updateSessionAndSources(
                pairing: self.pairedPairing, microphonePermission: .granted,
                session: .notLive, sourceStates: [.observer: .active], backlogCount: 0,
                awaitingMarkConfirmation: false, hasPendingFolderFiles: pending, canSayCaughtUp: !pending
            ))
            var stored = try XCTUnwrap(mirror.snapshot())
            XCTAssertTrue(stored.backlogKnown)
            XCTAssertEqual(stored.backlogCount, 0)
            let expected: ObserverStatusPresentation = pending ? .waitingToSync : .caughtUp
            XCTAssertEqual(ObserverStatusPresentations.small(snapshot: stored, sourceKind: .observer), expected)
            XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: stored), expected)
            XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: stored), expected)
            stored.awaitingMarkConfirmation = true
            XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: stored), .awaitingMarkConfirmation(count: 0))
            stored.backlogKnown = false
            XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: stored), .unavailable)
        }
    }

    @MainActor
    func testAWidgetSaysCaughtUpOnlyWhenTheAppSaidSo() throws {
        let mirror = self.makeMirror()
        for (canSay, backlog) in [(false, 0), (false, 2), (true, 2), (true, 0)] {
            self.assertSuccess(mirror.updateSessionAndSources(
                pairing: self.pairedPairing, microphonePermission: .granted,
                session: .notLive, sourceStates: [.observer: .active], backlogCount: backlog,
                awaitingMarkConfirmation: false, canSayCaughtUp: canSay
            ))
            let stored = try XCTUnwrap(mirror.snapshot())
            let expected: ObserverStatusPresentation = backlog > 0 ? .waiting(count: backlog) : canSay ? .caughtUp : .connected
            XCTAssertEqual(ObserverStatusPresentations.small(snapshot: stored, sourceKind: .observer), expected)
            XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: stored), expected)
            XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: stored), expected)
        }
    }

    @MainActor
    func testDecodesPreUpgradeSnapshotWithJournalGapAndAudioInterruptedAndOmitsOnReencode() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: dateSource)
        let preUpgradeJSON = Data("""
        {
          "schemaVersion": 1,
          "writtenAt": \(now.timeIntervalSinceReferenceDate),
          "pairing": { "journalName": "sol", "isPaired": true },
          "microphonePermission": { "granted": {} },
          "session": { "notLive": {} },
          "sourceStates": [{ "observer": {} }, { "active": {} }],
          "backlogCount": 0,
          "backlogKnown": true,
          "hasPendingFolderFiles": false,
          "awaitingMarkConfirmation": false,
          "journalGap": true,
          "audioInterrupted": true
        }
        """.utf8)
        try preUpgradeJSON.write(to: self.snapshotURL)

        let decoded = try XCTUnwrap(mirror.snapshot())
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: decoded, sourceKind: .observer), .connected)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: decoded), .connected)
        XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: decoded), .connected)

        let reencoded = try JSONEncoder().encode(decoded)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertNil(jsonObject["journalGap"])
        XCTAssertNil(jsonObject["audioInterrupted"])
    }

    @MainActor
    func testBacklogReadabilityChangesPersistWithTheSameZeroCount() throws {
        let mirror = self.makeMirror()
        for known in [false, true] {
            self.assertSuccess(mirror.updateSessionAndSources(
                pairing: self.pairedPairing, microphonePermission: .granted,
                session: .notLive, sourceStates: [:], backlogCount: 0,
                awaitingMarkConfirmation: false, backlogKnown: known
            ))
            let stored = try XCTUnwrap(mirror.snapshot())
            XCTAssertEqual(stored.backlogCount, 0)
            XCTAssertEqual(stored.backlogKnown, known)
        }
    }

    @MainActor
    func testFreshSnapshotReturnsValuesAndWritesBytesAtContainerPath() throws {
        let mirror = self.makeMirror()
        let sourceStates: [SourceKind: SourceState] = [.observer: .active, .location: .off]

        self.assertSuccess(mirror.writePairing(journalName: "sol"))
        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.pairedPairing,
                microphonePermission: .granted,
                session: .live(mode: .meeting, startedAt: Date(timeIntervalSince1970: 1_776_144_000)),
                sourceStates: sourceStates,
                backlogCount: 9,
                awaitingMarkConfirmation: false
            )
        )

        let data = try Data(contentsOf: self.snapshotURL)
        let stored = try JSONDecoder().decode(AppGroupMirror.Snapshot.self, from: data)
        XCTAssertEqual(stored, mirror.snapshot())
        XCTAssertEqual(stored.schemaVersion, AppGroupMirror.Snapshot.currentSchemaVersion)
        XCTAssertEqual(stored.pairing, AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true))
        XCTAssertEqual(stored.microphonePermission, .granted)
        XCTAssertEqual(stored.sourceStates, sourceStates)
        XCTAssertEqual(stored.backlogCount, 9)
        XCTAssertFalse(stored.awaitingMarkConfirmation)
    }

    @MainActor
    func testWritesAdvanceWrittenAtForPairingAndSessionChanges() throws {
        let dateSource = AppGroupMirrorDateSource(Date(timeIntervalSince1970: 1_776_144_000))
        let mirror = self.makeMirror(dateSource: dateSource)

        self.assertSuccess(mirror.writePairing(journalName: "sol"))
        let pairingWrite = try XCTUnwrap(mirror.snapshot())

        dateSource.value = pairingWrite.writtenAt.addingTimeInterval(1)
        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.pairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )
        let sessionWrite = try XCTUnwrap(mirror.snapshot())

        XCTAssertGreaterThan(sessionWrite.writtenAt, pairingWrite.writtenAt)
    }

    @MainActor
    func testMicrophonePermissionOnlyChangeWritesWithinHeartbeat() throws {
        let dateSource = AppGroupMirrorDateSource(Date(timeIntervalSince1970: 1_776_144_000))
        let mirror = self.makeMirror(dateSource: dateSource)

        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .undetermined,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )
        let firstWrite = try XCTUnwrap(mirror.snapshot())

        dateSource.value = firstWrite.writtenAt.addingTimeInterval(1)
        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )

        let updated = try XCTUnwrap(mirror.snapshot())
        XCTAssertEqual(updated.microphonePermission, .granted)
        XCTAssertEqual(updated.writtenAt, dateSource.value)
    }

    @MainActor
    func testUnchangedSessionWritesOnlyAtTheHeartbeatInterval() throws {
        let dateSource = AppGroupMirrorDateSource(Date(timeIntervalSince1970: 1_776_144_000))
        let mirror = self.makeMirror(dateSource: dateSource)

        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )
        let firstWrite = try XCTUnwrap(mirror.snapshot())

        dateSource.value = firstWrite.writtenAt.addingTimeInterval(29)
        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )
        XCTAssertEqual(mirror.snapshot()?.writtenAt, firstWrite.writtenAt)

        dateSource.value = firstWrite.writtenAt.addingTimeInterval(31)
        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )
        XCTAssertEqual(mirror.snapshot()?.writtenAt, dateSource.value)
    }

    @MainActor
    func testBacklogIsWrittenFromTransferTotalsUntilTheNextWrite() throws {
        let transferRoot = self.rootURL.appendingPathComponent("Transfers", isDirectory: true)
        let transfer = makeTransferCutoverHarness(rootURL: transferRoot)
        let mobileUploader = MobileSegmentUploader(
            transferEngine: transfer.engine,
            store: MobileSegmentStore(rootURL: self.rootURL.appendingPathComponent("MobileSegment", isDirectory: true)),
            clock: MockObserverClock()
        )
        let mobile = MobileSegmentTransferHolder(
            transferEngine: transfer.engine,
            mirror: transfer.mirror,
            uploader: mobileUploader
        )
        let share = ShareTransferHolder(
            transferEngine: transfer.engine,
            mirror: transfer.mirror,
            store: ShareImportStore(cacheRootURL: self.rootURL.appendingPathComponent("Share", isDirectory: true))
        )
        transfer.mirror.apply(snapshot: self.transferSnapshot(
            mobile: self.sourceStatus(queued: 2, attention: 1),
            watch: self.sourceStatus(queued: 5, attention: 6),
            share: self.sourceStatus(queued: 7, attention: 8)
        ))
        let totals = uploadTotals(mobileSegment: mobile, watch: transfer.watch, share: share)
        let mirror = self.makeMirror()

        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: totals.pending + totals.failed,
                awaitingMarkConfirmation: false
            )
        )
        XCTAssertEqual(mirror.snapshot()?.backlogCount, 29)

        transfer.mirror.apply(snapshot: self.transferSnapshot(
            mobile: self.sourceStatus(queued: 0, attention: 0),
            watch: self.sourceStatus(queued: 0, attention: 0),
            share: self.sourceStatus(queued: 0, attention: 0)
        ))

        XCTAssertEqual(mirror.snapshot()?.backlogCount, 29)
    }

    @MainActor
    func testPairingWriteDoesNotReviveStaleSessionData() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: dateSource)
        let stale = self.snapshot(writtenAt: now.addingTimeInterval(-61))
        try JSONEncoder().encode(stale).write(to: self.snapshotURL)

        self.assertSuccess(mirror.writePairing(journalName: "current"))

        let result = try XCTUnwrap(mirror.snapshot())
        XCTAssertEqual(result.pairing, AppGroupMirror.PairingSnapshot(journalName: "current", isPaired: true))
        XCTAssertEqual(result.session, .notLive)
        XCTAssertNil(result.microphonePermission)
        XCTAssertEqual(result.sourceStates, [:])
        XCTAssertEqual(result.backlogCount, 0)
        XCTAssertFalse(result.awaitingMarkConfirmation)
    }

    @MainActor
    func testSessionWriteReplacesStaleSnapshotEvenWhenValuesAreUnchanged() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: dateSource)
        let stale = AppGroupMirror.Snapshot(
            schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
            writtenAt: now.addingTimeInterval(-61),
            pairing: self.unpairedPairing,
            microphonePermission: .granted,
            session: .notLive,
            sourceStates: [:],
            backlogCount: 0,
            awaitingMarkConfirmation: false
        )
        try JSONEncoder().encode(stale).write(to: self.snapshotURL)

        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [:],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )

        XCTAssertEqual(mirror.snapshot()?.writtenAt, now)
    }

    @MainActor
    func testSessionWriteUsesPassedPairingAfterCorruptFile() throws {
        let mirror = self.makeMirror()
        let pairing = AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true)
        try Data("not json".utf8).write(to: self.snapshotURL)

        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: pairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 3,
                awaitingMarkConfirmation: false
            )
        )

        XCTAssertEqual(mirror.snapshot()?.pairing, pairing)
    }

    @MainActor
    func testSnapshotReturnsUnknownForUnsupportedSchemaVersion() throws {
        let mirror = self.makeMirror()
        let unsupported = self.snapshot(
            writtenAt: Date(),
            schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion + 1
        )
        try JSONEncoder().encode(unsupported).write(to: self.snapshotURL)

        XCTAssertNil(mirror.snapshot())
    }

    @MainActor
    func testDecodesLegacySnapshotWithoutMicrophonePermission() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: dateSource)
        let legacy = LegacyAppGroupMirrorSnapshot(
            schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
            writtenAt: now,
            pairing: self.pairedPairing,
            session: .notLive,
            sourceStates: [.observer: .off],
            backlogCount: 4
        )

        try JSONEncoder().encode(legacy).write(to: self.snapshotURL)

        let snapshot = try XCTUnwrap(mirror.snapshot())
        XCTAssertNil(snapshot.microphonePermission)
        XCTAssertEqual(snapshot.pairing, self.pairedPairing)
        XCTAssertEqual(snapshot.sourceStates, [.observer: .off])
        XCTAssertFalse(snapshot.awaitingMarkConfirmation)
    }

    @MainActor
    func testDecodesPreUpgradeSnapshotWithoutAwaitingMarkConfirmation() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: dateSource)
        let preUpgrade = PreUpgradeAppGroupMirrorSnapshot(
            schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
            writtenAt: now,
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: .notLive,
            sourceStates: [.observer: .off],
            backlogCount: 4
        )

        try JSONEncoder().encode(preUpgrade).write(to: self.snapshotURL)

        let snapshot = try XCTUnwrap(mirror.snapshot())
        XCTAssertFalse(snapshot.awaitingMarkConfirmation)
        XCTAssertEqual(snapshot.pairing, self.pairedPairing)
        XCTAssertEqual(snapshot.microphonePermission, .granted)
        XCTAssertEqual(snapshot.sourceStates, [.observer: .off])
    }

    @MainActor
    func testRoundTripsAwaitingMarkConfirmationKey() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: dateSource)

        for expected in [true, false] {
            let snapshot = AppGroupMirror.Snapshot(
                schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
                writtenAt: now,
                pairing: self.pairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .active],
                backlogCount: 2,
                awaitingMarkConfirmation: expected
            )
            try JSONEncoder().encode(snapshot).write(to: self.snapshotURL)

            let read = try XCTUnwrap(mirror.snapshot())
            XCTAssertEqual(read.awaitingMarkConfirmation, expected)
            XCTAssertEqual(read.writtenAt, now)
        }
    }

    @MainActor
    func testAwaitingMarkConfirmationChangeWritesWithinHeartbeat() throws {
        let dateSource = AppGroupMirrorDateSource(Date(timeIntervalSince1970: 1_776_144_000))
        let mirror = self.makeMirror(dateSource: dateSource)

        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )
        let firstWrite = try XCTUnwrap(mirror.snapshot())
        XCTAssertFalse(firstWrite.awaitingMarkConfirmation)

        dateSource.value = firstWrite.writtenAt.addingTimeInterval(1)
        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: true
            )
        )

        let secondWrite = try XCTUnwrap(mirror.snapshot())
        XCTAssertTrue(secondWrite.awaitingMarkConfirmation)
        XCTAssertEqual(secondWrite.writtenAt, dateSource.value)

        dateSource.value = secondWrite.writtenAt.addingTimeInterval(1)
        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 0,
                awaitingMarkConfirmation: false
            )
        )

        let thirdWrite = try XCTUnwrap(mirror.snapshot())
        XCTAssertFalse(thirdWrite.awaitingMarkConfirmation)
        XCTAssertEqual(thirdWrite.writtenAt, dateSource.value)
    }

    @MainActor
    func testWritePairingPreservesNotAwaitingAndSubsequentAwaitingWriteAdvancesWithinHeartbeat() throws {
        let dateSource = AppGroupMirrorDateSource(Date(timeIntervalSince1970: 1_776_144_000))
        let mirror = self.makeMirror(dateSource: dateSource)
        let sourceStates: [SourceKind: SourceState] = [.observer: .active, .location: .off]
        let session: AppGroupMirror.SessionState = .live(mode: .meeting, startedAt: dateSource.value)

        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.unpairedPairing,
                microphonePermission: .granted,
                session: session,
                sourceStates: sourceStates,
                backlogCount: 5,
                awaitingMarkConfirmation: false
            )
        )
        let initialWrite = try XCTUnwrap(mirror.snapshot())

        self.assertSuccess(mirror.writePairing(journalName: "sol"))
        let pairingWrite = try XCTUnwrap(mirror.snapshot())
        XCTAssertFalse(pairingWrite.awaitingMarkConfirmation)
        XCTAssertEqual(pairingWrite.microphonePermission, initialWrite.microphonePermission)
        XCTAssertEqual(pairingWrite.session, initialWrite.session)
        XCTAssertEqual(pairingWrite.sourceStates, initialWrite.sourceStates)
        XCTAssertEqual(pairingWrite.backlogCount, initialWrite.backlogCount)
        XCTAssertEqual(pairingWrite.pairing, AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true))

        dateSource.value = pairingWrite.writtenAt.addingTimeInterval(1)
        let micPermission = try XCTUnwrap(pairingWrite.microphonePermission)
        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: pairingWrite.pairing,
                microphonePermission: micPermission,
                session: pairingWrite.session,
                sourceStates: pairingWrite.sourceStates,
                backlogCount: pairingWrite.backlogCount,
                awaitingMarkConfirmation: true
            )
        )
        let awaitingWrite = try XCTUnwrap(mirror.snapshot())
        XCTAssertTrue(awaitingWrite.awaitingMarkConfirmation)
        XCTAssertEqual(awaitingWrite.writtenAt, dateSource.value)
    }

    @MainActor
    func testClearPairingOnAwaitingSnapshotStoresNotAwaiting() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let mirror = self.makeMirror(dateSource: dateSource)

        self.assertSuccess(
            mirror.updateSessionAndSources(
                pairing: self.pairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .active],
                backlogCount: 1,
                awaitingMarkConfirmation: true
            )
        )
        let beforeClear = try XCTUnwrap(mirror.snapshot())
        XCTAssertTrue(beforeClear.awaitingMarkConfirmation)

        self.assertSuccess(mirror.clearPairing())
        let afterClear = try XCTUnwrap(mirror.snapshot())
        XCTAssertFalse(afterClear.awaitingMarkConfirmation)
        XCTAssertFalse(afterClear.pairing.isPaired)
    }

    @MainActor
    func testUnchangedHeartbeatRefreshesWrittenAtWithoutReloadingTimelines() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let reloadCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let mirror = self.makeMirror(
            dateSource: dateSource,
            reloadTimelines: { reloadCount.withLock { $0 += 1 } }
        )
        let live = AppGroupMirror.SessionState.live(mode: .meeting, startedAt: now)

        // Initial write reloads timelines once.
        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: live,
            sourceStates: [.observer: .active],
            backlogCount: 0,
            awaitingMarkConfirmation: false
        ))
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        // Unchanged within 30 s skips both disk write and timeline reload.
        dateSource.value = now.addingTimeInterval(29)
        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: live,
            sourceStates: [.observer: .active],
            backlogCount: 0,
            awaitingMarkConfirmation: false
        ))
        XCTAssertEqual(mirror.snapshot()?.writtenAt, now)
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        // Unchanged heartbeat at +31 s refreshes writtenAt on disk without reloading timelines.
        dateSource.value = now.addingTimeInterval(31)
        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: live,
            sourceStates: [.observer: .active],
            backlogCount: 0,
            awaitingMarkConfirmation: false
        ))
        XCTAssertEqual(mirror.snapshot()?.writtenAt, dateSource.value)
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        // Recovery from a stale file (> 60 s old) reloads timelines even with identical semantic fields.
        dateSource.value = now.addingTimeInterval(92)
        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: live,
            sourceStates: [.observer: .active],
            backlogCount: 0,
            awaitingMarkConfirmation: false
        ))
        XCTAssertEqual(mirror.snapshot()?.writtenAt, dateSource.value)
        XCTAssertEqual(reloadCount.withLock { $0 }, 2)

        // Semantic state change reloads timelines.
        dateSource.value = now.addingTimeInterval(95)
        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: live,
            sourceStates: [.observer: .active],
            backlogCount: 1,
            awaitingMarkConfirmation: false
        ))
        XCTAssertEqual(mirror.snapshot()?.backlogCount, 1)
        XCTAssertEqual(reloadCount.withLock { $0 }, 3)

        // Unavailable container failure never reloads timelines.
        let failedReloads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let failingMirror = AppGroupMirror(
            rootURLProvider: { throw AppGroupContainerError.unavailable(identifier: "test") },
            now: { dateSource.value },
            reloadTimelines: { failedReloads.withLock { $0 += 1 } }
        )
        guard case .failure(.containerUnavailable) = failingMirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: live,
            sourceStates: [.observer: .active],
            backlogCount: 0,
            awaitingMarkConfirmation: false
        ) else {
            return XCTFail("expected unavailable container failure")
        }
        XCTAssertEqual(failedReloads.withLock { $0 }, 0)
    }

    @MainActor
    func testRefreshLiveHeartbeatAdvancesWrittenAtWithoutReloadingTimelines() throws {
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = AppGroupMirrorDateSource(now)
        let reloadCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let mirror = self.makeMirror(
            dateSource: dateSource,
            reloadTimelines: { reloadCount.withLock { $0 += 1 } }
        )
        let live = AppGroupMirror.SessionState.live(mode: .meeting, startedAt: now)

        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: live,
            sourceStates: [.observer: .active],
            backlogCount: 2,
            awaitingMarkConfirmation: false
        ))
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        // Heartbeats keep a live snapshot fresh past 60 s without reloading timelines.
        dateSource.value = now.addingTimeInterval(25)
        self.assertSuccess(mirror.refreshLiveHeartbeat())
        XCTAssertEqual(mirror.snapshot()?.writtenAt, dateSource.value)
        XCTAssertEqual(mirror.snapshot()?.backlogCount, 2)
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        dateSource.value = now.addingTimeInterval(55)
        self.assertSuccess(mirror.refreshLiveHeartbeat())
        XCTAssertEqual(mirror.snapshot()?.writtenAt, dateSource.value)
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        dateSource.value = now.addingTimeInterval(85)
        XCTAssertNotNil(mirror.snapshot())

        // Stale snapshot (> 60 s since last write) is not revived.
        dateSource.value = now.addingTimeInterval(116)
        self.assertSuccess(mirror.refreshLiveHeartbeat())
        XCTAssertNil(mirror.snapshot())

        // Non-live snapshot is left untouched by refreshLiveHeartbeat.
        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: .notLive,
            sourceStates: [.observer: .off],
            backlogCount: 0,
            awaitingMarkConfirmation: false
        ))
        let notLiveWrittenAt = dateSource.value
        dateSource.value = notLiveWrittenAt.addingTimeInterval(25)
        self.assertSuccess(mirror.refreshLiveHeartbeat())
        XCTAssertEqual(mirror.snapshot()?.writtenAt, notLiveWrittenAt)

        // Unavailable container surfaces .containerUnavailable so callers can retry at 5 s.
        let unavailableMirror = AppGroupMirror(
            rootURLProvider: { throw AppGroupContainerError.unavailable(identifier: "test") },
            now: { dateSource.value },
            reloadTimelines: {}
        )
        guard case .failure(.containerUnavailable) = unavailableMirror.refreshLiveHeartbeat() else {
            return XCTFail("expected unavailable container failure from refreshLiveHeartbeat")
        }

        // Non-ENOENT read error surfaces .writeFailed instead of silently succeeding.
        let unreadablePath = self.snapshotURL.path
        XCTAssertEqual(chmod(unreadablePath, 0o000), 0)
        defer { _ = chmod(unreadablePath, 0o644) }
        guard case .failure(.writeFailed) = mirror.refreshLiveHeartbeat() else {
            return XCTFail("expected read failure from refreshLiveHeartbeat on unreadable snapshot")
        }
        XCTAssertEqual(chmod(unreadablePath, 0o644), 0)
    }

    @MainActor
    func testRefreshLiveHeartbeatOffMainRunsOffMainAndHonorsCancellation() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_776_144_000)
        let lockedNow = OSAllocatedUnfairLock<Date>(initialState: baseNow)
        let reloadCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let offMainObserved = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let rootURL = try XCTUnwrap(self.rootURL)

        let mirror = AppGroupMirror(
            rootURLProvider: {
                offMainObserved.withLock { $0.append(!Thread.isMainThread) }
                return rootURL
            },
            now: { lockedNow.withLock { $0 } },
            reloadTimelines: { reloadCount.withLock { $0 += 1 } }
        )
        let live = AppGroupMirror.SessionState.live(mode: .meeting, startedAt: baseNow)

        self.assertSuccess(mirror.updateSessionAndSources(
            pairing: self.pairedPairing,
            microphonePermission: .granted,
            session: live,
            sourceStates: [.observer: .active],
            backlogCount: 1,
            awaitingMarkConfirmation: false
        ))
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        // Off-main heartbeat advances writtenAt off the main thread without reloading timelines.
        lockedNow.withLock { $0 = baseNow.addingTimeInterval(25) }
        offMainObserved.withLock { $0 = [] }
        self.assertSuccess(await mirror.refreshLiveHeartbeatOffMain())
        XCTAssertEqual(offMainObserved.withLock { $0 }, [true], "refreshLiveHeartbeatOffMain must run off the main thread")
        XCTAssertEqual(mirror.snapshot()?.writtenAt, baseNow.addingTimeInterval(25))
        XCTAssertEqual(reloadCount.withLock { $0 }, 1)

        // Already-cancelled task skips disk I/O completely.
        lockedNow.withLock { $0 = baseNow.addingTimeInterval(40) }
        offMainObserved.withLock { $0 = [] }
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await mirror.refreshLiveHeartbeatOffMain()
        }
        self.assertSuccess(await preCancelled.value)
        XCTAssertEqual(offMainObserved.withLock { $0 }, [], "pre-cancelled heartbeat must not touch disk")
        XCTAssertEqual(mirror.snapshot()?.writtenAt, baseNow.addingTimeInterval(25))

        // Mid-flight cancellation between read and write prevents writing a stale timestamp.
        let enteredNow = DispatchSemaphore(value: 0)
        let releaseNow = DispatchSemaphore(value: 0)
        let gatedMirror = AppGroupMirror(
            rootURLProvider: { rootURL },
            now: {
                if !Thread.isMainThread {
                    enteredNow.signal()
                    releaseNow.wait()
                }
                return lockedNow.withLock { $0 }
            },
            reloadTimelines: {}
        )
        let inFlight = Task { await gatedMirror.refreshLiveHeartbeatOffMain() }
        var released = false
        defer {
            if !released { releaseNow.signal() }
        }
        let reachedNow = await TestSemaphore.wait(enteredNow, timeout: .now() + 5)
        XCTAssertEqual(reachedNow, .success)
        inFlight.cancel()
        try await Task.sleep(for: .milliseconds(20))
        released = true
        releaseNow.signal()
        self.assertSuccess(await inFlight.value)
        XCTAssertEqual(mirror.snapshot()?.writtenAt, baseNow.addingTimeInterval(25), "cancelled heartbeat must not write after cancel")
    }

    @MainActor
    func testConcurrentOffMainHeartbeatNeverResurrectsNotLiveOrClearedPairing() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_776_144_000)
        let lockedNow = OSAllocatedUnfairLock<Date>(initialState: baseNow)
        let gateState = OSAllocatedUnfairLock<(entered: DispatchSemaphore?, release: DispatchSemaphore?)>(
            initialState: (nil, nil)
        )
        let rootURL = try XCTUnwrap(self.rootURL)
        let mirror = AppGroupMirror(
            rootURLProvider: { rootURL },
            now: {
                let current = lockedNow.withLock { $0 }
                // Intercept the off-main heartbeat inside `refreshLiveHeartbeatLocked` after
                // `Data(contentsOf:)` has already decoded `.live` and before `writeLocked`.
                if !Thread.isMainThread {
                    let gates = gateState.withLock { $0 }
                    if let entered = gates.entered, let release = gates.release {
                        entered.signal()
                        _ = release.wait(timeout: .now() + .seconds(2))
                    }
                }
                return current
            },
            reloadTimelines: {}
        )
        let live = AppGroupMirror.SessionState.live(mode: .meeting, startedAt: baseNow)

        // Deterministically overlap off-main heartbeat read->write with @MainActor transition to .notLive.
        // Without `ioLock`, @MainActor writes `.notLive` immediately while the heartbeat is paused at `now()`,
        // and the heartbeat then overwrites it with its stale `.live` snapshot upon release.
        for iteration in 0..<10 {
            let start = baseNow.addingTimeInterval(Double(iteration) * 100)
            gateState.withLock { $0 = (nil, nil) }
            lockedNow.withLock { $0 = start }
            self.assertSuccess(mirror.updateSessionAndSources(
                pairing: self.pairedPairing,
                microphonePermission: .granted,
                session: live,
                sourceStates: [.observer: .active],
                backlogCount: 1,
                awaitingMarkConfirmation: false
            ))

            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            gateState.withLock { $0 = (entered, release) }
            lockedNow.withLock { $0 = start.addingTimeInterval(25) }

            let heartbeat = Task.detached { await mirror.refreshLiveHeartbeatOffMain() }
            let waited = await TestSemaphore.wait(entered, timeout: .now() + .seconds(2))
            XCTAssertEqual(waited, .success, "iteration \(iteration): heartbeat did not reach now()")
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                release.signal()
            }
            self.assertSuccess(mirror.updateSessionAndSources(
                pairing: self.pairedPairing,
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.observer: .off],
                backlogCount: 1,
                awaitingMarkConfirmation: false
            ))
            self.assertSuccess(await heartbeat.value)
            gateState.withLock { $0 = (nil, nil) }

            let finalSnapshot = try XCTUnwrap(mirror.snapshot())
            XCTAssertEqual(finalSnapshot.session, .notLive, "iteration \(iteration): heartbeat resurrected .live")
        }

        // Deterministically overlap off-main heartbeat read->write with @MainActor clearPairing().
        for iteration in 0..<10 {
            let start = baseNow.addingTimeInterval(5_000 + Double(iteration) * 100)
            gateState.withLock { $0 = (nil, nil) }
            lockedNow.withLock { $0 = start }
            self.assertSuccess(mirror.updateSessionAndSources(
                pairing: self.pairedPairing,
                microphonePermission: .granted,
                session: live,
                sourceStates: [.observer: .active],
                backlogCount: 1,
                awaitingMarkConfirmation: false
            ))

            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            gateState.withLock { $0 = (entered, release) }
            lockedNow.withLock { $0 = start.addingTimeInterval(25) }

            let heartbeat = Task.detached { await mirror.refreshLiveHeartbeatOffMain() }
            let waited = await TestSemaphore.wait(entered, timeout: .now() + .seconds(2))
            XCTAssertEqual(waited, .success, "iteration \(iteration): heartbeat did not reach now()")
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                release.signal()
            }
            self.assertSuccess(mirror.clearPairing())
            self.assertSuccess(await heartbeat.value)
            gateState.withLock { $0 = (nil, nil) }

            let finalSnapshot = try XCTUnwrap(mirror.snapshot())
            XCTAssertFalse(finalSnapshot.pairing.isPaired, "iteration \(iteration): heartbeat resurrected pairing")
            XCTAssertNil(finalSnapshot.pairing.journalName, "iteration \(iteration): heartbeat resurrected journalName")
        }
    }
}

@MainActor
private extension AppGroupMirrorTests {
    func makeMirror(
        dateSource: AppGroupMirrorDateSource? = nil,
        reloadTimelines: @escaping @Sendable () -> Void = {}
    ) -> AppGroupMirror {
        let rootURL = self.rootURL!
        return AppGroupMirror(
            rootURLProvider: { rootURL },
            now: { dateSource?.value ?? Date() },
            reloadTimelines: reloadTimelines
        )
    }

    var snapshotURL: URL {
        self.rootURL.appendingPathComponent(AppGroupMirror.Snapshot.fileName)
    }

    var pairedPairing: AppGroupMirror.PairingSnapshot {
        AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true)
    }

    var unpairedPairing: AppGroupMirror.PairingSnapshot {
        AppGroupMirror.PairingSnapshot(journalName: nil, isPaired: false)
    }

    func snapshot(
        writtenAt: Date,
        schemaVersion: Int = AppGroupMirror.Snapshot.currentSchemaVersion
    ) -> AppGroupMirror.Snapshot {
        AppGroupMirror.Snapshot(
            schemaVersion: schemaVersion,
            writtenAt: writtenAt,
            pairing: AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true),
            microphonePermission: .granted,
            session: .live(mode: .meeting, startedAt: writtenAt),
            sourceStates: [.observer: .active, .location: .off],
            backlogCount: 4
        )
    }

    func sourceStatus(queued: Int, attention: Int) -> TransferSourceStatusSnapshot {
        TransferSourceStatusSnapshot(
            queuedCount: queued,
            attentionCount: attention,
            inFlightCount: 0,
            deliveredCount: 0,
            droppedCount: 0,
            lastDeliveredAt: nil,
            lastErrorDetail: nil,
            recentErrorCount: 0,
            bytesPerSecond: 0
        )
    }

    func transferSnapshot(
        mobile: TransferSourceStatusSnapshot,
        watch: TransferSourceStatusSnapshot,
        share: TransferSourceStatusSnapshot
    ) -> TransferStatusSnapshot {
        TransferStatusSnapshot(
            counters: .empty,
            paused: false,
            policyPaused: false,
            backoffPendingCount: 0,
            soonestNextAttemptAt: nil,
            endpointHeld: false,
            lastEventSummary: nil,
            lastUpdatedAt: Date(),
            sources: [
                ObserverAudioTransferSource.mobileSegment: mobile,
                ObserverAudioTransferSource.watch: watch,
                ObserverAudioTransferSource.share: share,
            ],
            aggregateBytesPerSecond: 0
        )
    }

    func assertSuccess(
        _ result: Result<Void, AppGroupMirror.StorageError>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if case .failure(let error) = result {
            XCTFail("unexpected mirror write failure: \(error)", file: file, line: line)
        }
    }
}
