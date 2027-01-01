// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

@MainActor
final class ObserverCaptureControlReloadSpy: ObserverCaptureControlReloading {
    private(set) var kinds: [String] = []
    var onReload: (() -> Void)?

    func reloadControls(ofKind kind: String) {
        self.kinds.append(kind)
        self.onReload?()
    }
}

private final class MirrorWriterDateSource: @unchecked Sendable {
    var value: Date

    init(_ value: Date) {
        self.value = value
    }
}

nonisolated final class ObserverCaptureControlMirrorWriterTests: XCTestCase {
    private var rootURL: URL!

    override func setUp() {
        super.setUp()
        self.rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ObserverCaptureControlMirrorWriterTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.rootURL)
        self.rootURL = nil
        super.tearDown()
    }

    @MainActor
    func testLaunchCorrectsCachedControlEvenAfterExpiryOrAnotherWritersOff() throws {
        let root = self.rootURL!
        let clock = MirrorWriterDateSource(Date(timeIntervalSince1970: 1_776_144_000))
        let mirror = AppGroupMirror(rootURLProvider: { root }, now: { clock.value }, reloadTimelines: {})
        let pairing = AppGroupMirror.PairingSnapshot(journalName: "mark", isPaired: true)
        for age in [0.0, 120.0] {
            let countTime = clock.value
            try mirror.updateSessionAndSources(
                pairing: pairing, microphonePermission: .granted,
                session: .live(mode: .meeting, startedAt: clock.value),
                sourceStates: [.observer: .active, .location: .active], backlogCount: 7,
                awaitingMarkConfirmation: false
            ).get()
            clock.value.addTimeInterval(age)
            let controls = ObserverCaptureControlReloadSpy()
            controls.onReload = {
                let stored = mirror.latestStoredSnapshot()
                XCTAssertEqual(stored?.snapshot.session, .notLive)
                XCTAssertFalse(ObserverCaptureControlState.value(
                    storedSnapshot: stored?.snapshot, isFresh: stored?.isFresh ?? false
                ).isOn)
            }
            ObserverCaptureControlMirrorWriter.resetAfterExit(mirror: mirror, controls: controls)
            let updated = try XCTUnwrap(mirror.snapshot())
            XCTAssertEqual(updated.pairing, pairing)
            XCTAssertEqual(updated.sourceStates[.location], age == 0 ? .active : nil)
            XCTAssertEqual(updated.backlogCount, 7)
            XCTAssertEqual(updated.countedAt, countTime)
            ObserverCaptureControlMirrorWriter.resetAfterExit(mirror: mirror, controls: controls)
            XCTAssertEqual(controls.kinds, [observerCaptureControlKind, observerCaptureControlKind])
        }
    }

    @MainActor
    func testLiveWriteReloadsControlsAndNextReadReflectsTheLiveState() {
        let rootURL = self.rootURL!
        let mirror = AppGroupMirror(rootURLProvider: { rootURL })
        let controls = ObserverCaptureControlReloadSpy()
        let startedAt = Date(timeIntervalSince1970: 1_776_144_000)

        let result = ObserverCaptureControlMirrorWriter.update(
            session: .live(mode: .meeting, startedAt: startedAt),
            mirror: mirror,
            controls: controls
        )

        guard case .success = result else {
            return XCTFail("expected app group mirror write to succeed")
        }
        XCTAssertEqual(controls.kinds, [observerCaptureControlKind])
        let stored = mirror.latestStoredSnapshot()
        XCTAssertEqual(stored?.isFresh, true)
        XCTAssertEqual(stored?.snapshot.microphonePermission, .undetermined)
        XCTAssertEqual(stored?.snapshot.backlogKnown, false)
        XCTAssertEqual(stored?.snapshot.sourceStates[.observer], .active)
        XCTAssertEqual(
            ObserverCaptureControlState.value(storedSnapshot: stored?.snapshot, isFresh: stored?.isFresh ?? false),
            ObserverCaptureControlValue(isOn: true, status: nil)
        )
    }

    @MainActor
    func testWriteCarriesExistingMicrophonePermissionForwardAndAppliesExplicitOverride() {
        let rootURL = self.rootURL!
        let mirror = AppGroupMirror(rootURLProvider: { rootURL })
        let controls = ObserverCaptureControlReloadSpy()
        let pairing = AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true)

        guard case .success = mirror.updateSessionAndSources(
            pairing: pairing,
            microphonePermission: .denied,
            session: .notLive,
            sourceStates: [.observer: .off, .location: .active],
            backlogCount: 2,
            awaitingMarkConfirmation: false,
            hasPendingFolderFiles: true,
            canSayCaughtUp: true
        ) else {
            return XCTFail("expected initial app group mirror write to succeed")
        }

        guard case .success = ObserverCaptureControlMirrorWriter.update(
            session: .live(mode: .meeting, startedAt: Date(timeIntervalSince1970: 1_776_144_000)),
            mirror: mirror,
            controls: controls
        ) else {
            return XCTFail("expected app group mirror write to succeed")
        }

        XCTAssertEqual(mirror.snapshot()?.microphonePermission, .denied)
        XCTAssertEqual(mirror.snapshot()?.sourceStates, [.observer: .active, .location: .active])
        XCTAssertEqual(mirror.snapshot()?.backlogKnown, true)
        XCTAssertEqual(mirror.snapshot()?.hasPendingFolderFiles, true)
        XCTAssertEqual(mirror.snapshot()?.canSayCaughtUp, true)
        XCTAssertEqual(controls.kinds, [observerCaptureControlKind])

        guard case .success = ObserverCaptureControlMirrorWriter.update(
            session: .notLive,
            microphonePermission: .granted,
            mirror: mirror,
            controls: controls
        ) else {
            return XCTFail("expected explicit permission override write to succeed")
        }

        XCTAssertEqual(mirror.snapshot()?.microphonePermission, .granted)
        XCTAssertEqual(mirror.snapshot()?.sourceStates, [.observer: .off, .location: .active])
        XCTAssertEqual(controls.kinds, [observerCaptureControlKind, observerCaptureControlKind])
    }

    @MainActor
    func testWritePreservesAwaitingMarkConfirmationTrue() {
        let rootURL = self.rootURL!
        let mirror = AppGroupMirror(rootURLProvider: { rootURL })
        let controls = ObserverCaptureControlReloadSpy()
        let pairing = AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true)

        guard case .success = mirror.updateSessionAndSources(
            pairing: pairing,
            microphonePermission: .granted,
            session: .notLive,
            sourceStates: [.observer: .off],
            backlogCount: 3,
            awaitingMarkConfirmation: true
        ) else {
            return XCTFail("expected initial app group mirror write to succeed")
        }

        guard case .success = ObserverCaptureControlMirrorWriter.update(
            session: .live(mode: .meeting, startedAt: Date(timeIntervalSince1970: 1_776_144_000)),
            mirror: mirror,
            controls: controls
        ) else {
            return XCTFail("expected app group mirror write to succeed")
        }

        let snapshot = mirror.snapshot()
        XCTAssertEqual(snapshot?.awaitingMarkConfirmation, true)
        XCTAssertEqual(snapshot?.backlogCount, 3)
        XCTAssertEqual(snapshot?.backlogKnown, true)
        XCTAssertEqual(controls.kinds, [observerCaptureControlKind])
    }

    @MainActor
    func testWritePreservesAwaitingMarkConfirmationFalse() {
        let rootURL = self.rootURL!
        let mirror = AppGroupMirror(rootURLProvider: { rootURL })
        let controls = ObserverCaptureControlReloadSpy()
        let pairing = AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true)

        guard case .success = mirror.updateSessionAndSources(
            pairing: pairing,
            microphonePermission: .granted,
            session: .notLive,
            sourceStates: [.observer: .off],
            backlogCount: 3,
            awaitingMarkConfirmation: false
        ) else {
            return XCTFail("expected initial app group mirror write to succeed")
        }

        guard case .success = ObserverCaptureControlMirrorWriter.update(
            session: .live(mode: .meeting, startedAt: Date(timeIntervalSince1970: 1_776_144_000)),
            mirror: mirror,
            controls: controls
        ) else {
            return XCTFail("expected app group mirror write to succeed")
        }

        let snapshot = mirror.snapshot()
        XCTAssertEqual(snapshot?.awaitingMarkConfirmation, false)
        XCTAssertEqual(snapshot?.backlogCount, 3)
        XCTAssertEqual(controls.kinds, [observerCaptureControlKind])
    }

    @MainActor
    func testStaleSnapshotPreservesPairingAndFlagsWithoutRevivingStaleBacklogOrLiveSession() throws {
        let rootURL = self.rootURL!
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = MirrorWriterDateSource(now)
        let mirror = AppGroupMirror(
            rootURLProvider: { rootURL },
            now: { dateSource.value },
            reloadTimelines: {}
        )
        let controls = ObserverCaptureControlReloadSpy()
        let stale = AppGroupMirror.Snapshot(
            schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
            writtenAt: now.addingTimeInterval(-61),
            pairing: AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true),
            microphonePermission: .granted,
            session: .live(mode: .meeting, startedAt: now.addingTimeInterval(-120)),
            sourceStates: [.observer: .active, .location: .active],
            backlogCount: 4,
            backlogKnown: true,
            awaitingMarkConfirmation: true
        )
        let snapshotURL = rootURL.appendingPathComponent(AppGroupMirror.Snapshot.fileName)
        try JSONEncoder().encode(stale).write(to: snapshotURL)

        XCTAssertNil(mirror.snapshot())
        let storedBefore = try XCTUnwrap(mirror.latestStoredSnapshot())
        XCTAssertFalse(storedBefore.isFresh)
        XCTAssertEqual(storedBefore.snapshot.pairing.isPaired, true)

        guard case .success = ObserverCaptureControlMirrorWriter.update(
            session: .notLive,
            microphonePermission: .granted,
            mirror: mirror,
            controls: controls
        ) else {
            return XCTFail("expected stale snapshot mirror write to succeed")
        }

        let updated = try XCTUnwrap(mirror.snapshot())
        XCTAssertEqual(updated.pairing, AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true))
        XCTAssertEqual(updated.session, .notLive)
        XCTAssertEqual(updated.sourceStates, [.observer: .off])
        XCTAssertEqual(updated.backlogCount, 4)
        XCTAssertFalse(updated.backlogKnown)
        XCTAssertTrue(updated.awaitingMarkConfirmation)
        XCTAssertEqual(controls.kinds, [observerCaptureControlKind])
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: updated), .unavailable)
    }

    @MainActor
    func testStartingAudioCarriesTheMinimumWithoutRenewingItsAge() throws {
        let rootURL = self.rootURL!
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let clock = MirrorWriterDateSource(now)
        let mirror = AppGroupMirror(rootURLProvider: { rootURL }, now: { clock.value }, reloadTimelines: {})
        let pairing = AppGroupMirror.PairingSnapshot(journalName: "mark", isPaired: true, identity: "a")
        try writeObserverWidgetSnapshot(
            mirror: mirror, pairing: pairing, microphonePermission: .granted, session: .notLive,
            sourceStates: [.location: .active], backlogCount: 5, awaitingMarkConfirmation: false,
            backlogKnown: false, hasPendingFolderFiles: true, canSayCaughtUp: true
        ).get()
        clock.value = now.addingTimeInterval(90)
        try ObserverCaptureControlMirrorWriter.update(
            session: .live(mode: .meeting, startedAt: clock.value), mirror: mirror,
            controls: ObserverCaptureControlReloadSpy()
        ).get()
        let widget = try XCTUnwrap(mirror.widgetSnapshot())
        XCTAssertEqual(widget.countedAt, now)
        XCTAssertEqual(widget.sourceStates, [.observer: .active])
        XCTAssertTrue(widget.canSayCaughtUp)
        XCTAssertTrue(widget.hasPendingFolderFiles)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: widget), .waiting(count: 5, minimum: true))
        clock.value = now.addingTimeInterval(86_401)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: mirror.widgetSnapshot()), .unavailable)
    }

    @MainActor
    func testColdBootPairingWriteThenIntentStartNeverClaimsFalseZeroBacklog() throws {
        let rootURL = self.rootURL!
        let now = Date(timeIntervalSince1970: 1_776_144_000)
        let dateSource = MirrorWriterDateSource(now)
        let mirror = AppGroupMirror(
            rootURLProvider: { rootURL },
            now: { dateSource.value },
            reloadTimelines: {}
        )
        let controls = ObserverCaptureControlReloadSpy()
        let stale = AppGroupMirror.Snapshot(
            schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
            writtenAt: now.addingTimeInterval(-180),
            pairing: AppGroupMirror.PairingSnapshot(journalName: "sol", isPaired: true),
            microphonePermission: .granted,
            session: .live(mode: .meeting, startedAt: now.addingTimeInterval(-240)),
            sourceStates: [.observer: .active],
            backlogCount: 4,
            backlogKnown: true,
            awaitingMarkConfirmation: true
        )
        try JSONEncoder().encode(stale).write(to: rootURL.appendingPathComponent(AppGroupMirror.Snapshot.fileName))

        // Cold process boot: AppConfig.init() writes pairing against the stale mirror before any intent runs.
        guard case .success = mirror.writePairing(journalName: nil) else {
            return XCTFail("expected pairing write to succeed")
        }
        let afterBoot = try XCTUnwrap(mirror.snapshot())
        XCTAssertEqual(afterBoot.session, .notLive)
        XCTAssertFalse(afterBoot.backlogKnown)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: afterBoot), .unavailable)

        // Action button starts audio without mounting DayHomeView.
        let startedAt = now.addingTimeInterval(2)
        dateSource.value = startedAt
        guard case .success = ObserverCaptureControlMirrorWriter.update(
            session: .live(mode: .meeting, startedAt: startedAt),
            microphonePermission: .granted,
            mirror: mirror,
            controls: controls
        ) else {
            return XCTFail("expected live mirror write to succeed")
        }

        // Subsequent 25 s heartbeats keep live session fresh while keeping backlogKnown == false.
        dateSource.value = startedAt.addingTimeInterval(25)
        guard case .success = mirror.refreshLiveHeartbeat() else {
            return XCTFail("expected live heartbeat to succeed")
        }
        let duringSession = try XCTUnwrap(mirror.snapshot())
        XCTAssertEqual(duringSession.session, .live(mode: .meeting, startedAt: startedAt))
        XCTAssertEqual(duringSession.pairing.isPaired, true)
        XCTAssertFalse(duringSession.backlogKnown)
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: duringSession, sourceKind: .observer), .unavailable)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: duringSession), .unavailable)
        XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: duringSession), .unavailable)
    }
}
