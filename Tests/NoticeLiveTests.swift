// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import SolstoneMobile
import UIKit
import UserNotifications
import WebKit
import XCTest
@testable import solstone_swift

nonisolated final class NoticeLiveTests: XCTestCase {
    private let idA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    private let idB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    private let generation = "cccccccccccccccccccccccccccccccc"
    private let otherGeneration = "dddddddddddddddddddddddddddddddd"
    private var on: NoticeLiveConsent { NoticeLiveConsent(ownerEnabled: true, authorization: .authorized) }

    func testSwiftDecideMatchesEverySharedVector() throws {
        let url = StringLiteralGrepSupport.worktreeRoot()
            .appendingPathComponent("vendor/solstone-notice-presentation/vectors/presentation.tsv")
        let text = try String(contentsOf: url, encoding: .utf8)
        let rows = text.split(whereSeparator: \.isNewline).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#") && !trimmed.hasPrefix("case ")
        }
        XCTAssertEqual(rows.count, 44)
        for row in rows {
            let column = row.split(whereSeparator: \.isWhitespace).map(String.init)
            XCTAssertEqual(column.count, 17, String(row))
            let fact = NoticeDecision.Fact(
                scopeChanged: column[1] == "1",
                sameScope: column[2] == "1",
                revision: try Self.revision(column[3]),
                arrival: try Self.arrival(column[4]),
                disposition: try Self.disposition(column[5]),
                alert: column[6] == "1",
                read: column[7] == "1",
                explicitUnread: column[8] == "1",
                settled: column[9] == "1",
                outstanding: column[10] == "1",
                permission: column[11] == "1",
                preference: column[12] == "1",
                foreground: column[13] == "1"
            )
            let decision = NoticeDecision.decide(fact)
            XCTAssertEqual(decision.effect, try Self.effect(column[14]), column[0])
            XCTAssertEqual(decision.accept, column[15] == "1", column[0])
            XCTAssertEqual(decision.remember, column[16] == "1", column[0])
        }
    }

    func testSamePortDoesNotOpenASecondWait() async {
        let rig = self.rig()
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 1)
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rig.transport.snapshot().count, 1)
    }

    func testRegistrationBumpDoesNotDropTheParkedNotice() async throws {
        let rig = self.rig()
        await rig.loop.setHoldBeforeApply(true)
        self.enqueueInterrupt(rig, title: "Kept")
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        let held = await rig.loop.waitForHold(count: 1)
        XCTAssertTrue(held)
        // A second scene reporting the same port bumps push registrationGeneration
        // and calls notePort with the same port and pairing; it must not drop the wait.
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await rig.loop.setHoldBeforeApply(false)
        await self.until { rig.poster.postsSnapshot().count == 1 }
        XCTAssertEqual(rig.poster.postsSnapshot().map(\.title), ["Kept"])
    }

    @MainActor
    func testPushManagerDuplicateTunnelConnectedDoesNotDropParkedWait() async throws {
        let ownerID = UUID()
        let token = NoticeLiveID.pairingToken(ownerID: ownerID, credentialCID: "pair-fp-dup")
        let transport = ScriptedTransport()
        let poster = ScriptedPoster()
        let store = NoticeLiveMemoryStore(load: .readable(.empty(pairing: 0)))
        let runtime = NoticeLiveRuntime(
            store: store,
            transport: transport,
            poster: poster,
            clock: ScriptedClock(),
            key: { nil },
            relevant: { _ in false },
            suppress: { _ in false },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(token: token, pairingGeneration: 0, fingerprint: "pair-fp-dup") },
            deliverNotice: { _, _, _ in }
        )
        let suiteName = "notice.live.dup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "push.ownerEnabled")
        let owner = PushRegistrationOwner(pairingGeneration: 0, ownerID: ownerID, credentialCID: "pair-fp-dup")
        let manager = PushNotificationManager(
            journalSendAllowed: { true },
            registrationOwner: { owner },
            defaults: defaults,
            session: .shared,
            keyStore: .memory(),
            retryDelays: [],
            sleep: { _ in },
            bundleIdentifierOverride: "app.solstone.swift",
            environmentOverride: "development",
            register: {},
            isSimulator: false,
            profileBytes: { nil },
            noticeLive: runtime
        )
        manager.setPermissionStateForTesting(.authorized)
        await runtime.loop.setHoldBeforeApply(true)
        transport.enqueueHTTP(self.http(self.listObject()))
        transport.enqueueHTTP(self.http(self.readyObject()))
        transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "HeldViaPushMgr")))
        await manager.handleTunnelConnected(localPort: 8474)
        // Drain NoticeLiveRuntime's queued noteTunnel task before registering waitForHold so
        // the initial notePort(8474) releaseHold() cannot cancel the hold waiter early.
        _ = await runtime.presentationOptions(category: "other", identifier: "flush", userInfo: [:])
        let held = await runtime.loop.waitForHold(count: 1)
        XCTAssertTrue(held)
        // Second scene connects on the same port, bumping PushNotificationManager.registrationGeneration.
        await manager.handleTunnelConnected(localPort: 8474)
        // Drain the duplicate noteTunnel task while the parked wait is held so the assertion exercises it.
        _ = await runtime.presentationOptions(category: "other", identifier: "flush", userInfo: [:])
        await runtime.loop.setHoldBeforeApply(false)
        await self.until { poster.postsSnapshot().count == 1 }
        XCTAssertEqual(poster.postsSnapshot().map(\.title), ["HeldViaPushMgr"])
        XCTAssertEqual(transport.snapshot().filter { $0.path.contains("limit=1") }.count, 1)
    }

    func testParkedWaitUsesTheHoldTimeoutAndAppliedRevision() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 4)))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 4)
        let calls = rig.transport.snapshot()
        XCTAssertTrue(calls[2].path.contains("limit=50"))
        XCTAssertFalse(calls[2].path.contains("cursor="))
        XCTAssertEqual(calls[2].timeout, .seconds(10))
        XCTAssertTrue(calls[3].path.contains("wait=25"))
        XCTAssertTrue(calls[3].path.contains("since=4"))
        XCTAssertTrue(calls[3].path.contains("generation=\(self.generation)"))
        XCTAssertEqual(calls[3].timeout, .seconds(30))
    }

    func testEmptyParkedResponseDoesNotBackOff() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(revision: 1, items: [])))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 5)
        XCTAssertTrue(rig.clock.sleepsSnapshot().isEmpty)
        let calls = rig.transport.snapshot()
        let waits = calls.filter { $0.path.contains("wait=25") }
        XCTAssertEqual(waits.count, 2)
        XCTAssertEqual(calls.filter { $0.path.contains("limit=1") }.count, 1)
        XCTAssertEqual(calls.filter { $0.path.contains("ready.json") }.count, 1)
        XCTAssertTrue(calls[4].path.contains("wait=25"))
    }

    func testAlertFalseOnParkedWaitStaysQuiet() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: false)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "Quiet")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertEqual(rig.latest()?.feedRevision, 2)
    }

    func testMixedBodyInterruptsOnlyTheNewNoticeAndClearsOnlyTheKnownOne() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idB, revision: 2, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 2, title: "Known")))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 3,
            items: [
                self.upsert(self.idB, revision: 3, alert: false),
                self.upsert(self.idA, revision: 3, alert: true),
                self.cancel(self.idB, revision: 3),
            ]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 3, title: "Quiet")))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 3, title: "New")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { rig.poster.postsSnapshot().count == 2 }
        await self.started(rig, 9)
        XCTAssertEqual(rig.poster.postsSnapshot().map(\.title), ["Known", "New"])
        let posted = rig.poster.postsSnapshot()
        let removed = rig.removedIDs()
        XCTAssertTrue(removed.contains(posted[0].identifier))
        XCTAssertFalse(removed.contains(posted[1].identifier))
    }

    func testLiveThenSealedInterruptsOnce() async {
        let rig = self.rig()
        self.enqueueInterrupt(rig, title: "Live")
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { rig.poster.postsSnapshot().count == 1 }
        let shown = await rig.loop.presentSealed(
            id: self.idA,
            osIdentifier: "remote-1",
            consent: self.on,
            osItems: []
        )
        XCTAssertFalse(shown.banner)
        XCTAssertFalse(shown.add)
        XCTAssertFalse(shown.remove.contains("remote-1"))
        XCTAssertEqual(rig.poster.postsSnapshot().count, 1)
        let stored = rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)
        XCTAssertEqual(stored?.osIdentifier, rig.poster.postsSnapshot().first?.identifier)
        XCTAssertNotEqual(stored?.osIdentifier, "remote-1")
    }

    func testSealedThenLiveDoesNotPostAgain() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(revision: 1, items: [])))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 5)
        let shown = await rig.loop.presentSealed(
            id: self.idA,
            osIdentifier: "remote-1",
            consent: self.on,
            osItems: []
        )
        XCTAssertTrue(shown.banner)
        XCTAssertFalse(shown.add)
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "Late")))
        await self.started(rig, 7)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        let stored = rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)
        XCTAssertEqual(stored?.osIdentifier, "remote-1")
        XCTAssertEqual(stored?.settled, true)
    }

    func testForegroundSampleSuppressesOnlyTheRenderedNotice() async {
        let shown = self.idA
        let rig = self.rig(blob: self.blob([]), relevant: { $0 == shown })
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        let visible = await rig.loop.presentSealed(
            id: self.idA,
            osIdentifier: "remote-a",
            consent: self.on,
            osItems: [],
            authenticatedPairing: 7
        )
        XCTAssertFalse(visible.banner)
        XCTAssertFalse(visible.add)
        let storedA = rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)
        XCTAssertEqual(storedA?.osIdentifier, "")
        XCTAssertEqual(storedA?.settled, true)
        let other = await rig.loop.presentSealed(
            id: self.idB,
            osIdentifier: "remote-b",
            consent: self.on,
            osItems: [],
            authenticatedPairing: 7
        )
        XCTAssertTrue(other.banner)
        XCTAssertFalse(other.add)
        XCTAssertEqual(
            rig.latest()?.reference(id: self.idB, pairing: 7, journal: self.generation)?.osIdentifier,
            "remote-b"
        )
    }

    func testForegroundSampleRechecksPairingBeforeCommit() async {
        let holder = LoopHold()
        let consent = NoticeLiveConsent(ownerEnabled: true, authorization: .authorized)
        let rig = self.rig(relevant: { _ in
            await holder.loop?.notePort(port: 4, pairing: 9, consent: consent)
            return true
        })
        holder.loop = rig.loop
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        let shown = await rig.loop.presentSealed(
            id: self.idA,
            osIdentifier: "remote-a",
            consent: self.on,
            osItems: [],
            authenticatedPairing: 7
        )
        XCTAssertEqual(shown, .quiet)
        let blob = rig.latest()
        XCTAssertEqual(blob?.pairingGeneration, 9)
        XCTAssertEqual(blob?.references.contains { $0.id == self.idA || $0.osIdentifier == "remote-a" }, false)
    }

    func testReadDuringReconcileClearsOnlyThatNotice() async {
        let rig = self.rig(blob: self.blob([
            self.reference(self.idA, os: "os-a"),
            self.reference(self.idB, os: "os-b"),
        ]))
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(
            revision: 10,
            ids: [self.idA],
            reads: [self.idA: true]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 4, read: false)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(revision: 10, items: [])))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertTrue(rig.removedIDs().contains("os-a"))
        XCTAssertFalse(rig.removedIDs().contains("os-b"))
        XCTAssertEqual(rig.latest()?.reference(id: self.idB, pairing: 7, journal: self.generation)?.osIdentifier, "os-b")
        let calls = rig.transport.snapshot()
        XCTAssertTrue(calls.contains { $0.path.contains("limit=50") })
        XCTAssertFalse(calls.contains { $0.path.contains("cursor=") })
        XCTAssertTrue(calls.contains { $0.path.contains("since=10") && $0.path.contains("wait=25") })
        XCTAssertFalse(calls.contains { $0.path.contains("since=14") })
        let revision = await rig.loop.feedRevision()
        XCTAssertEqual(revision, 10)
    }

    func testContentRevisionDoesNotBlockAReadOnPageOne() async {
        let rig = self.rig(blob: self.blob([
            self.reference(self.idA, os: "os-a", revision: 12),
            self.reference(self.idB, os: "os-b", revision: 8),
        ], feed: 12))
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(
            revision: 13,
            ids: [self.idA],
            reads: [self.idA: true],
            contentRevisions: [self.idA: 1]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 1, read: false)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(revision: 13, items: [])))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        let calls = rig.transport.snapshot()
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertTrue(rig.removedIDs().contains("os-a"))
        XCTAssertFalse(rig.removedIDs().contains("os-b"))
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.feedRevision, 12)
        XCTAssertEqual(rig.latest()?.reference(id: self.idB, pairing: 7, journal: self.generation)?.osIdentifier, "os-b")
        XCTAssertEqual(rig.latest()?.reference(id: self.idB, pairing: 7, journal: self.generation)?.feedRevision, 8)
        XCTAssertEqual(calls.filter { $0.path.contains("limit=50") }.count, 1)
        XCTAssertEqual(calls.filter { $0.path == "/api/notifications/\(self.idB)" }.count, 1)
        XCTAssertFalse(calls.contains { $0.path == "/api/notifications/\(self.idA)" })
        XCTAssertFalse(calls.contains { $0.path.contains("cursor=") })
        XCTAssertTrue(calls.contains { $0.path.contains("wait=25") && $0.path.contains("since=13&") })
        XCTAssertFalse(calls.contains { $0.path.contains("since=1&") })
        let revision = await rig.loop.feedRevision()
        XCTAssertEqual(revision, 13)
    }

    func testContentRevisionDoesNotBlockAReadOffPageOne() async {
        let rig = self.rig(blob: self.blob([
            self.reference(self.idA, os: "os-a", revision: 12),
            self.reference(self.idB, os: "os-b", revision: 8),
        ], feed: 12))
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(
            revision: 13,
            ids: [self.idB],
            contentRevisions: [self.idB: 1]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 1, read: true)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(revision: 13, items: [])))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        let calls = rig.transport.snapshot()
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertTrue(rig.removedIDs().contains("os-a"))
        XCTAssertFalse(rig.removedIDs().contains("os-b"))
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "")
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.feedRevision, 12)
        XCTAssertEqual(rig.latest()?.reference(id: self.idB, pairing: 7, journal: self.generation)?.osIdentifier, "os-b")
        XCTAssertEqual(rig.latest()?.reference(id: self.idB, pairing: 7, journal: self.generation)?.feedRevision, 8)
        XCTAssertEqual(calls.filter { $0.path.contains("limit=50") }.count, 1)
        XCTAssertEqual(calls.filter { $0.path == "/api/notifications/\(self.idA)" }.count, 1)
        XCTAssertFalse(calls.contains { $0.path == "/api/notifications/\(self.idB)" })
        XCTAssertFalse(calls.contains { $0.path.contains("cursor=") })
        XCTAssertTrue(calls.contains { $0.path.contains("wait=25") && $0.path.contains("since=13&") })
        XCTAssertFalse(calls.contains { $0.path.contains("since=1&") })
        let revision = await rig.loop.feedRevision()
        XCTAssertEqual(revision, 13)
    }

    func testSourcesAndLiveActivityStay() async {
        let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-a")]))
        rig.poster.seed(NoticeLiveOSItem(identifier: "sources-1", verifiedNoticeID: nil, category: "SOLSTONE_SOURCES", liveActivity: false))
        rig.poster.seed(NoticeLiveOSItem(identifier: "activity-1", verifiedNoticeID: self.idA, category: "", liveActivity: true))
        rig.poster.seed(NoticeLiveOSItem(identifier: "other-time", verifiedNoticeID: nil, category: "", liveActivity: false))
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.cancel(self.idA, revision: 2)]
        )))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 5)
        let removed = rig.removedIDs()
        XCTAssertTrue(removed.contains("os-a"))
        XCTAssertFalse(removed.contains("sources-1"))
        XCTAssertFalse(removed.contains("activity-1"))
        XCTAssertFalse(removed.contains("other-time"))
    }

    func testReferenceIsSavedBeforeTheCursorAdvances() async {
        let rig = self.rig()
        self.enqueueInterrupt(rig, title: "Saved")
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { rig.poster.postsSnapshot().count == 1 }
        await self.started(rig, 6)
        let durable = rig.store.saves.contains { blob in
            blob.feedRevision == 1
                && blob.reference(id: self.idA, pairing: 7, journal: self.generation)?.feedRevision == 2
        }
        XCTAssertTrue(durable)
        XCTAssertGreaterThanOrEqual(rig.latest()?.feedRevision ?? 0, 2)
    }

    func testRestartDoesNotPostASettledNotice() async {
        let rig = self.rig(blob: self.blob([
            self.reference(self.idA, os: "os-a", revision: 2, settled: true),
        ], feed: 2))
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 2, ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 3,
            items: [self.upsert(self.idA, revision: 3, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 3, title: "Again")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "os-a")
    }

    func testOnlyABooleanLinksFlagInterrupts() async {
        let strings: [Any?] = ["true", false, nil]
        for links in strings {
            let rig = self.rig()
            self.enqueueInterrupt(rig, links: links, title: "No")
            await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
            await self.started(rig, 6)
            XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        }
        let readyMiss = self.rig()
        readyMiss.transport.enqueueHTTP(self.http(self.listObject()))
        readyMiss.transport.enqueueHTTP(self.http([:], status: 404))
        readyMiss.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        readyMiss.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        readyMiss.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2)))
        await readyMiss.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(readyMiss, 6)
        XCTAssertTrue(readyMiss.poster.postsSnapshot().isEmpty)

        for status in [404, 501] {
            let rig = self.rig()
            rig.transport.enqueueHTTP(self.http([:], status: status))
            await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
            await self.until { await rig.loop.isUnsupported() }
            XCTAssertFalse(rig.transport.snapshot().contains { $0.path.contains("/changes") })
        }
        let other = self.rig()
        other.transport.enqueueHTTP(self.http(["protocol_version": 2, "generation": self.generation, "revision": 1]))
        await other.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { await other.loop.isUnsupported() }
        XCTAssertFalse(other.transport.snapshot().contains { $0.path.contains("/changes") })
    }

    func testMissingReadyStillCancels() async {
        let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-a")]))
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(NoticeLiveHTTP(status: 404, body: Data()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.cancel(self.idA, revision: 2)],
            links: false
        )))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 5)
        XCTAssertTrue(rig.removedIDs().contains("os-a"))
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
    }

    func testOlderJournalDoesNotAskForChanges() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(["protocol_version": 1], status: 404))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { await rig.loop.isUnsupported() }
        XCTAssertFalse(rig.transport.snapshot().contains { $0.path.contains("/api/notifications/changes") })
    }

    func testDowngradeStillCancels() async {
        let rig = self.rig()
        self.enqueueInterrupt(rig, id: self.idA, title: "First")
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { rig.poster.postsSnapshot().count == 1 }
        let posted = rig.poster.postsSnapshot()[0].identifier
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 3,
            items: [
                self.cancel(self.idA, revision: 3),
                self.upsert(self.idB, revision: 3, alert: true),
            ],
            links: nil
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 3, title: "After")))
        await self.started(rig, 8)
        XCTAssertEqual(rig.poster.postsSnapshot().count, 1)
        XCTAssertTrue(rig.removedIDs().contains(posted))
    }

    func testRetryableListStatusesThenProceed() async {
        let rig = self.rig()
        for status in [500, 401, 423] {
            rig.transport.enqueueHTTP(self.http(["protocol_version": 1], status: status))
        }
        self.enqueueInterrupt(rig, title: "Later")
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { rig.poster.postsSnapshot().count == 1 }
        XCTAssertGreaterThanOrEqual(rig.clock.sleepsSnapshot().count, 3)
        XCTAssertEqual(rig.poster.postsSnapshot().first?.title, "Later")
    }

    func testOutstandingMissingFromThePageIsFetchedAndAMissingDetailWithdraws() async {
        let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-a")], feed: 3))
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 5)))
        rig.transport.enqueueHTTP(self.http([:], status: 404))
        rig.transport.enqueueHTTP(self.http(self.changesObject(revision: 5, items: [])))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 5)
        XCTAssertTrue(rig.transport.snapshot().contains { $0.path == "/api/notifications/\(self.idA)" })
        XCTAssertTrue(rig.removedIDs().contains("os-a"))
        let revision = await rig.loop.feedRevision()
        XCTAssertGreaterThanOrEqual(revision, 5)
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.settled, true)
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "")
    }

    func testDetailFailureHoldsTheCursor() async {
        let failures: [Result<NoticeLiveHTTP, Error>] = [
            .success(self.http([:], status: 500)),
            .success(self.http([:], status: 423)),
            .failure(URLError(.networkConnectionLost)),
        ]
        for failure in failures {
            let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-a")], feed: 4))
            rig.transport.enqueueHTTP(self.http(self.listObject()))
            rig.transport.enqueueHTTP(self.http(self.readyObject()))
            rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 9)))
            rig.transport.enqueue(failure)
            await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
            await self.started(rig, 5)
            let revision = await rig.loop.feedRevision()
            XCTAssertEqual(revision, 4)
            XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "os-a")
            XCTAssertFalse(rig.removedIDs().contains("os-a"))
        }
    }

    func testExplicitUnreadDoesNotClearOrRing() async {
        let rig = self.rig(blob: self.blob([
            self.reference(self.idA, os: "os-a", revision: 1, settled: true, wasRead: true),
        ], feed: 1))
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, read: false)))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertFalse(rig.removedIDs().contains("os-a"))
    }

    func testAURLDoesNotProveTheVisibleDetail() {
        XCTAssertNil(NoticeVisibleRead.noticeID(nil))
        XCTAssertNil(NoticeVisibleRead.noticeID(NSNull()))
        XCTAssertNil(NoticeVisibleRead.noticeID(false))
        XCTAssertNil(NoticeVisibleRead.noticeID("/app/notifications/\(self.idA)"))
        XCTAssertNil(NoticeVisibleRead.noticeID(self.idA.uppercased()))
        XCTAssertEqual(NoticeVisibleRead.noticeID(self.idA), self.idA)
        XCTAssertTrue(NoticeVisibleRead.script.contains("__solstoneVisibleNoticeId"))
        XCTAssertFalse(NoticeVisibleRead.script.contains("location"))
    }

    @MainActor
    func testMissingPageIsNotVisibleEvidence() async {
        let started = ContinuousClock.now
        let matched = await NoticeJournalSurface.matched(self.idA, budget: .milliseconds(200))
        XCTAssertFalse(matched)
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(500))
    }

    func testRenderedDetailSuppressesOnlyThatNotice() async {
        let seen = SampleLog()
        let shown = self.idA
        let rig = self.rig(suppress: { id in
            seen.add(id)
            return id == shown
        })
        self.enqueueInterrupt(rig, title: "Shown")
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertEqual(seen.snapshot(), [self.idA])
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "")

        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 3,
            items: [self.upsert(self.idB, revision: 3, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 3, title: "Other")))
        await self.started(rig, 8)
        XCTAssertEqual(seen.snapshot(), [self.idA, self.idB])
        XCTAssertEqual(rig.poster.postsSnapshot().count, 1)
        XCTAssertEqual(
            rig.latest()?.reference(id: self.idB, pairing: 7, journal: self.generation)?.osIdentifier.isEmpty,
            false
        )
    }

    func testUnknownVisibleDetailKeepsTheAlert() async {
        let seen = SampleLog()
        let rig = self.rig(suppress: { id in
            seen.add(id)
            return false
        })
        self.enqueueInterrupt(rig, title: "Missed")
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertEqual(seen.snapshot(), [self.idA])
        XCTAssertEqual(rig.poster.postsSnapshot().count, 1)
    }

    func testSettledUpdateDoesNotSampleThePage() async {
        let seen = SampleLog()
        let rig = self.rig(
            blob: self.blob([self.reference(self.idA, os: "os-a", settled: true)], feed: 1),
            suppress: { id in
                seen.add(id)
                return true
            }
        )
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: false)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "Quiet")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(seen.snapshot().isEmpty)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "os-a")
    }

    func testInlineOnlyWhenTheNoticeIsTheVisibleOne() async {
        let shown = self.idA
        let rig = self.rig(relevant: { $0 == shown })
        self.enqueueInterrupt(rig, title: "Shown")
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.settled, true)
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "")
    }

    @MainActor
    func testCoveredSceneIsNotInline() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.isHidden = false
        let webView = WKWebView(frame: window.bounds)
        window.addSubview(webView)
        let open = DashboardAdmission(preference: preference)
        XCTAssertFalse(open.covered)
        XCTAssertTrue(NoticeJournalSurface.allowsSample(page: webView, admission: open, appState: .active))
        XCTAssertNil(NoticeVisibleRead.noticeID(nil))
        XCTAssertEqual(NoticeVisibleRead.noticeID(self.idA), self.idA)
        await preference.setEnabled(true)
        let covered = DashboardAdmission(preference: preference)
        XCTAssertTrue(covered.covered)
        XCTAssertFalse(NoticeJournalSurface.allowsSample(page: webView, admission: covered, appState: .active))
    }

    func testOwnerOffClearsAndDoesNotPostWhileTheLoopRuns() async {
        let idC = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-a")]))
        rig.poster.seed(NoticeLiveOSItem(identifier: "apns-c", verifiedNoticeID: idC, category: "", liveActivity: false))
        rig.poster.seed(NoticeLiveOSItem(identifier: "apns-keep", verifiedNoticeID: self.idB, category: "", liveActivity: false))
        let consent = NoticeLiveConsent(ownerEnabled: false, authorization: .authorized)
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA, idC, self.idB])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, ids: [idC, self.idB])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [
                self.upsert(self.idB, revision: 2, alert: true),
                self.cancel(idC, revision: 2),
            ]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 2, title: "Off")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: consent)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertTrue(rig.removedIDs().contains("os-a"))
        XCTAssertTrue(rig.removedIDs().contains("apns-c"))
        XCTAssertFalse(rig.removedIDs().contains("apns-keep"))
        XCTAssertTrue(rig.transport.snapshot().contains { $0.path.contains("/changes") })
    }

    func testDenialClearsOutstandingLocalAlerts() async {
        let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-a")]))
        let consent = NoticeLiveConsent(ownerEnabled: true, authorization: .denied)
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        await rig.loop.notePort(port: 9, pairing: 7, consent: consent)
        await self.started(rig, 4)
        XCTAssertTrue(rig.removedIDs().contains("os-a"))
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
    }

    func testProvisionalDoesNotInterruptOrClear() async {
        let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-a")]))
        let consent = NoticeLiveConsent(ownerEnabled: true, authorization: .provisional)
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idB, revision: 2, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 2, title: "Quiet")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: consent)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertFalse(rig.removedIDs().contains("os-a"))
    }

    func testAuthenticatedSealedIsStoredBeforeTheFlag() {
        var book = NoticeLiveBook(blob: .empty(pairing: 7))
        book.blob.journalGeneration = self.generation
        let shown = book.deliverSealed(
            id: self.idA,
            osIdentifier: "remote-1",
            consent: self.on,
            relevant: false,
            osItems: []
        )
        XCTAssertEqual(shown, .banner)
        XCTAssertFalse(book.links)
        XCTAssertFalse(book.ready)
        let stored = book.blob.reference(id: self.idA, pairing: 7, journal: self.generation)
        XCTAssertEqual(stored?.osIdentifier, "remote-1")
        XCTAssertEqual(stored?.settled, true)
        let other = book.deliverSealed(
            id: "not-a-notice",
            osIdentifier: "remote-2",
            consent: self.on,
            relevant: false,
            osItems: []
        )
        XCTAssertEqual(other, .banner)
        XCTAssertNil(book.blob.reference(id: "not-a-notice", pairing: 7, journal: self.generation))
        let off = book.deliverSealed(
            id: self.idB,
            osIdentifier: "remote-b",
            consent: NoticeLiveConsent(ownerEnabled: false, authorization: .authorized),
            relevant: false,
            osItems: []
        )
        XCTAssertEqual(off, .quiet)
        XCTAssertNil(book.blob.reference(id: self.idB, pairing: 7, journal: self.generation))
        let provisional = book.deliverSealed(
            id: self.idB,
            osIdentifier: "remote-b",
            consent: NoticeLiveConsent(ownerEnabled: true, authorization: .provisional),
            relevant: false,
            osItems: []
        )
        XCTAssertEqual(provisional, .quiet)
        XCTAssertNil(book.blob.reference(id: self.idB, pairing: 7, journal: self.generation))
        let denied = book.deliverSealed(
            id: self.idB,
            osIdentifier: "remote-b",
            consent: NoticeLiveConsent(ownerEnabled: true, authorization: .denied),
            relevant: false,
            osItems: []
        )
        XCTAssertEqual(denied, .quiet)
        XCTAssertNil(book.blob.reference(id: self.idB, pairing: 7, journal: self.generation))
        book.ready = true
        book.links = true
        let again = book.planUpsert(
            change: NoticeLiveChange(id: self.idA, revision: 2, op: .upsert, alert: true),
            detail: NoticeLiveDetail(
                generation: self.generation, id: self.idA, revision: 2, state: .event, read: false, title: "Late", body: "There"
            ),
            phase: .parked,
            consent: self.on,
            relevant: false,
            osItems: []
        )
        XCTAssertFalse(again.wantsPost)
        let cancel = book.planCancel(
            change: NoticeLiveChange(id: self.idA, revision: 3, op: .cancel, alert: false),
            consent: self.on,
            osItems: []
        )
        XCTAssertEqual(cancel.effect, .clear)
        XCTAssertTrue(cancel.remove.contains("remote-1"))
        XCTAssertFalse(cancel.remove.contains("remote-b"))
    }

    func testColdPairingDoesNotBindASealedNotice() async {
        var book = NoticeLiveBook(blob: .empty(pairing: 0))
        let shown = book.deliverSealed(
            id: self.idA,
            osIdentifier: "remote-1",
            consent: self.on,
            relevant: false,
            osItems: []
        )
        XCTAssertEqual(shown, .banner)
        XCTAssertTrue(book.blob.references.isEmpty)
        let rig = self.rig()
        let cold = await rig.loop.presentSealed(
            id: self.idA,
            osIdentifier: "remote-1",
            consent: self.on,
            osItems: []
        )
        XCTAssertEqual(cold, .banner)
        XCTAssertNil(rig.latest()?.reference(id: self.idA, pairing: 0, journal: ""))
        XCTAssertEqual(rig.transport.snapshot().count, 0)
    }

    func testZeroPairingDoesNotStartTheLoop() async {
        let rig = self.rig()
        await rig.loop.notePort(port: 9, pairing: 0, consent: self.on)
        XCTAssertEqual(rig.transport.snapshot().count, 0)
        await rig.loop.notePort(port: 9, pairing: nil, consent: self.on)
        XCTAssertEqual(rig.transport.snapshot().count, 0)
    }

    func testPairingChangeAfterTheKeyIsReadStaysQuiet() async {
        let rig = self.rig()
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 1)
        let shown = await rig.loop.presentSealed(
            id: self.idA,
            osIdentifier: "remote-1",
            consent: self.on,
            osItems: [],
            authenticatedPairing: 8
        )
        XCTAssertEqual(shown, .quiet)
        XCTAssertNil(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation))
        XCTAssertNil(rig.latest()?.reference(id: self.idA, pairing: 7, journal: ""))
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
    }

    func testSealedBeforeTheFlagSuppressesTheMatchingLiveUpsert() async {
        let rig = self.rig()
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 1)
        let first = await rig.loop.presentSealed(
            id: self.idA,
            osIdentifier: "remote-a",
            consent: self.on,
            osItems: []
        )
        let second = await rig.loop.presentSealed(
            id: self.idB,
            osIdentifier: "remote-b",
            consent: self.on,
            osItems: []
        )
        XCTAssertEqual(first, .banner)
        XCTAssertEqual(second, .banner)
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(
            revision: 1,
            ids: [self.idA, self.idB]
        )))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "Late")))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 3,
            items: [self.cancel(self.idA, revision: 3)],
            links: nil
        )))
        await self.started(rig, 7)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        let removed = rig.removedIDs()
        XCTAssertTrue(removed.contains("remote-a"))
        XCTAssertFalse(removed.contains("remote-b"))
        let blob = rig.latest()
        XCTAssertEqual(blob?.journalGeneration, self.generation)
        XCTAssertEqual(blob?.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "")
        XCTAssertEqual(blob?.reference(id: self.idB, pairing: 7, journal: self.generation)?.osIdentifier, "remote-b")
        let waits = rig.transport.snapshot().filter { $0.path.contains("wait=25") }
        XCTAssertFalse(waits.isEmpty)
        XCTAssertTrue(waits.allSatisfy { $0.timeout > .seconds(25) && $0.timeout != .seconds(5) })
    }

    func testParkedSourceRequestPassesTheHoldTimeout() async throws {
        let client = RecordingSource()
        let transport = NoticeLivePairedTransport(client: client)
        transport.setPort(9)
        let path = "/api/notifications/changes?generation=\(self.generation)&since=1&wait=25"
        let response = try await transport.get(path: path, timeout: .seconds(30))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(client.recorded.count, 1)
        XCTAssertEqual(client.recorded[0].port, 9)
        XCTAssertEqual(client.recorded[0].path, path)
        XCTAssertGreaterThan(client.recorded[0].timeout, .seconds(25))
        XCTAssertNotEqual(client.recorded[0].timeout, .seconds(5))
    }

    func testColdTapOpensTheStoredNoticeOnce() {
        let identifier = "solstone.notice.\(self.idA)"
        let stored = self.blob([self.reference(self.idA, os: identifier)])
        let memory = NoticeLiveMemoryStore(load: .readable(stored))
        memory.setUnreadable()
        let opened = SampleLog()
        let opening = NoticeLiveOpening(store: memory, pairing: 7, journal: self.generation) { opened.add($0) }
        let forged: [AnyHashable: Any] = [
            "solstone.open": "/app/notifications/\(self.idB)",
            "id": self.idB,
        ]
        XCTAssertTrue(opening.retain(identifier: identifier, userInfo: forged))
        XCTAssertTrue(opening.retain(identifier: identifier, userInfo: forged))
        XCTAssertTrue(opened.snapshot().isEmpty)
        memory.setLoad(.readable(stored))
        opening.storeBecameReadable()
        XCTAssertEqual(opened.snapshot(), [self.idA])
        opening.storeBecameReadable()
        XCTAssertEqual(opened.snapshot(), [self.idA])
    }

    func testReadableColdTapAdoptsTheStoredScope() {
        let identifier = "solstone.notice.\(self.idA)"
        let stored = self.blob([self.reference(self.idA, os: identifier)])
        let memory = NoticeLiveMemoryStore(load: .readable(stored))
        let opened = SampleLog()
        let opening = NoticeLiveOpening(store: memory, pairing: 0, journal: "") { opened.add($0) }
        XCTAssertTrue(opening.retain(identifier: identifier, userInfo: ["solstone.open": "/app/notifications/\(self.idB)"]))
        XCTAssertEqual(opened.snapshot(), [self.idA])
    }

    func testForgedStaleAndUnknownTapsDoNotOpen() {
        let identifier = "solstone.notice.\(self.idA)"
        let stored = self.blob([self.reference(self.idA, os: identifier)])
        let memory = NoticeLiveMemoryStore(load: .readable(stored))
        let opened = SampleLog()
        let opening = NoticeLiveOpening(store: memory, pairing: 7, journal: self.generation) { opened.add($0) }
        XCTAssertFalse(opening.retain(identifier: "solstone.notice.\(self.idB)", userInfo: ["id": self.idA]))
        XCTAssertFalse(opening.retain(identifier: "SOLSTONE_SOURCES", userInfo: ["solstone.open": "/app/notifications/\(self.idA)"]))
        opening.noteScope(pairing: 8, journal: self.otherGeneration)
        XCTAssertFalse(opening.retain(identifier: identifier, userInfo: [:]))
        memory.setUnreadable()
        let held = NoticeLiveOpening(store: memory, pairing: 7, journal: self.generation) { opened.add($0) }
        XCTAssertTrue(held.retain(identifier: identifier, userInfo: [:]))
        XCTAssertTrue(opened.snapshot().isEmpty)
    }

    func testOpenerCanReenterRetain() {
        let identifier = "solstone.notice.\(self.idA)"
        let stored = self.blob([self.reference(self.idA, os: identifier)])
        let memory = NoticeLiveMemoryStore(load: .readable(stored))
        let hold = OpeningHold()
        let opened = SampleLog()
        let other = self.idB
        hold.opening = NoticeLiveOpening(store: memory, pairing: 7, journal: self.generation) { id in
            opened.add(id)
            _ = hold.opening?.retain(identifier: "solstone.notice.\(other)", userInfo: [:])
        }
        XCTAssertEqual(hold.opening?.retain(identifier: identifier, userInfo: [:]), true)
        XCTAssertEqual(opened.snapshot(), [self.idA])
    }

    func testCapDropsSettledBeforeAnOutstandingReference() throws {
        // Real posted/sealed outstanding alerts have settled == true AND non-empty osIdentifier.
        // Cleared/inline settled references have settled == true AND empty osIdentifier.
        let olderOutstanding = self.reference(self.idA, os: "os-live-old", settled: true)
        var nonOutstandingSettled: [NoticeLiveReference] = []
        for index in 0..<64 {
            nonOutstandingSettled.append(self.reference(String(format: "%032x", index + 1), os: "", settled: true))
        }
        let (kept, evicted) = NoticeLiveCodec.limit(self.blob([olderOutstanding] + nonOutstandingSettled))
        XCTAssertEqual(kept.references.count, 64)
        XCTAssertTrue(kept.references.contains { $0.id == self.idA && $0.osIdentifier == "os-live-old" })
        XCTAssertTrue(evicted.isEmpty)

        var outstandingOnly: [NoticeLiveReference] = []
        for index in 0..<65 {
            outstandingOnly.append(self.reference(String(format: "%032x", index + 1), os: "os-\(index)", settled: true))
        }
        let (capped, removed) = NoticeLiveCodec.limit(self.blob(outstandingOnly))
        XCTAssertEqual(capped.references.count, 64)
        XCTAssertFalse(capped.references.contains { $0.osIdentifier == "os-0" })
        XCTAssertEqual(removed, ["os-0"])
    }

    func testStoredJsonOmitsNoticeText() throws {
        let blob = self.blob([self.reference(self.idA, os: "os-a")])
        let data = try NoticeLiveCodec.encode(blob)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["title"])
        XCTAssertNil(object["body"])
        XCTAssertNil(object["path"])
        let references = try XCTUnwrap(object["references"] as? [[String: Any]])
        XCTAssertEqual(references.count, 1)
        XCTAssertNil(references[0]["title"])
        XCTAssertNil(references[0]["body"])
        XCTAssertNil(references[0]["path"])
    }

    func testKeychainQueryIsThisDeviceOnly() {
        let query = NoticeLiveKeychain.addQuery(data: Data([1]))
        XCTAssertEqual(query[kSecAttrService as String] as? String, "app.solstone.notice-live")
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, "notice-references")
        XCTAssertFalse((query[kSecAttrAccount as String] as? String) == "push-key")
        XCTAssertEqual(query[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertTrue((query[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue == false)
    }

    func testRememberFalseDoesNotClearSettled() {
        var book = NoticeLiveBook(blob: self.blob([
            self.reference(self.idA, os: "os-a", revision: 1, settled: true),
        ], feed: 1))
        book.ready = true
        book.links = true
        let change = NoticeLiveChange(id: self.idA, revision: 2, op: .upsert, alert: true)
        let detail = NoticeLiveDetail(
            generation: self.generation, id: self.idA, revision: 2, state: .event, read: false, title: "Catch", body: "Up"
        )
        let plan = book.planUpsert(
            change: change,
            detail: detail,
            phase: .snapshot,
            consent: self.on,
            relevant: false,
            osItems: []
        )
        XCTAssertTrue(plan.accept)
        XCTAssertFalse(plan.remember)
        XCTAssertFalse(plan.wantsPost)
        book.commit(change: change, detail: detail, plan: plan, osIdentifier: nil)
        let stored = book.blob.reference(id: self.idA, pairing: 7, journal: self.generation)
        XCTAssertEqual(stored?.settled, true)
        XCTAssertEqual(stored?.osIdentifier, "os-a")
        XCTAssertEqual(stored?.feedRevision, 2)
    }

    func testFailedPostDoesNotAdvanceOrSettle() async {
        let rig = self.rig()
        rig.poster.failNextPost()
        self.enqueueInterrupt(rig, title: "Retry")
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "Retry")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { rig.poster.postsSnapshot().count == 1 }
        await self.started(rig, 8)
        XCTAssertEqual(rig.poster.postsSnapshot().count, 1)
        XCTAssertEqual(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)?.settled, true)
        XCTAssertGreaterThanOrEqual(rig.latest()?.feedRevision ?? 0, 2)
    }

    func testEmptyTextDoesNotPostButAcceptsTheRevision() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "", body: "")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        let stored = rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation)
        XCTAssertEqual(stored?.settled, false)
        XCTAssertEqual(stored?.feedRevision, 2)
        XCTAssertGreaterThanOrEqual(rig.latest()?.feedRevision ?? 0, 2)
    }

    func testStaleBodyAfterRepairIsDiscarded() async {
        let rig = self.rig(blob: self.blob([self.reference(self.idB, os: "os-old-pair", settled: true)], feed: 1))
        await rig.loop.setHoldBeforeApply(true)
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idB])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, ids: [self.idB])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        let held = await rig.loop.waitForHold(count: 1)
        XCTAssertTrue(held)
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 3)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(revision: 3, items: [])))
        await rig.loop.notePort(port: 9, pairing: 8, consent: self.on, dropHold: true)
        await self.started(rig, 8)
        XCTAssertTrue(rig.removedIDs().contains("os-old-pair"))
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertFalse(rig.transport.snapshot().contains { $0.path == "/api/notifications/\(self.idA)" })
        XCTAssertNil(rig.latest()?.reference(id: self.idA, pairing: 8, journal: self.generation))
        XCTAssertNil(rig.latest()?.reference(id: self.idA, pairing: 7, journal: self.generation))
    }

    func testResetKeepsTheFirstSnapshotRevision() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 10)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 14,
            items: [self.upsert(self.idA, revision: 14, alert: true)],
            reset: true
        )))
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 10)))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 8)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertFalse(rig.transport.snapshot().contains { $0.path.contains("/api/notifications/\(self.idA)") })
        XCTAssertTrue(rig.transport.snapshot().contains { $0.path.contains("wait=25") && $0.path.contains("since=10") })
        XCTAssertFalse(rig.transport.snapshot().contains { $0.path.contains("since=14") })
        let revision = await rig.loop.feedRevision()
        XCTAssertEqual(revision, 10)
    }

    func testGenerationChangeDropsThePreviousScope() async {
        let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-a")], feed: 2))
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA], generation: self.otherGeneration)))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(
            revision: 4,
            generation: self.otherGeneration
        )))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 4)
        XCTAssertTrue(rig.removedIDs().contains("os-a"))
        XCTAssertEqual(rig.latest()?.journalGeneration, self.otherGeneration)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
    }

    func testLocalContentCarriesOnlyTheToken() {
        let content = NoticeLivePresenter.content(identifier: "solstone.notice.\(self.idA)", title: "Title", body: "Body")
        XCTAssertEqual(content.userInfo.count, 1)
        XCTAssertEqual(content.userInfo[NoticeLivePresenter.tokenKey] as? String, "solstone.notice.\(self.idA)")
        XCTAssertEqual(content.threadIdentifier, "")
        XCTAssertEqual(content.categoryIdentifier, "SOLSTONE_NOTICE")
        let banner = NoticeLivePresenter.options(for: .banner)
        XCTAssertTrue(banner.contains(.banner))
        XCTAssertTrue(NoticeLivePresenter.options(for: .quiet).isEmpty)
    }

    func testSourcesDoNotNavigateOrUseTheSheetPath() throws {
        let root = StringLiteralGrepSupport.worktreeRoot().appendingPathComponent("Sources/NoticeLive")
        let files = try StringLiteralGrepSupport.swiftFiles(under: root)
        XCTAssertFalse(files.isEmpty)
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("journalInitialPath"), url.lastPathComponent)
            XCTAssertFalse(text.contains("pendingRoute"), url.lastPathComponent)
        }
        let loop = try String(contentsOf: root.appendingPathComponent("NoticeLiveLoop.swift"), encoding: .utf8)
        XCTAssertFalse(loop.contains("registrationGeneration"))
        let scene = try String(
            contentsOf: StringLiteralGrepSupport.worktreeRoot().appendingPathComponent("Sources/SolstoneSceneDelegate.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(scene.contains("tapRouter.intake"))
        XCTAssertFalse(scene.contains("retainColdTap"))
        XCTAssertEqual(scene.components(separatedBy: "storeBecameReadable").count - 1, 1)
        let router = try String(
            contentsOf: StringLiteralGrepSupport.worktreeRoot().appendingPathComponent("Sources/Push/NotificationTapRouter.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(router.contains("retainColdTap"))
        XCTAssertEqual(router.components(separatedBy: "presentationOptions").count - 1, 1)
        XCTAssertFalse(router.contains("NoticeRecovery.presentation"))
        let delegate = try String(
            contentsOf: StringLiteralGrepSupport.worktreeRoot().appendingPathComponent("Sources/Push/AppDelegate.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(delegate.contains("acceptResolvedLiveNotice"))
        XCTAssertTrue(delegate.contains(".notice(id: id)"))
        XCTAssertTrue(delegate.contains("noticeLive: NoticeLiveRuntime.shared"))
        XCTAssertEqual(delegate.components(separatedBy: "protectedDataDidBecomeAvailableNotification").count - 1, 1)
        XCTAssertEqual(delegate.components(separatedBy: "storeBecameReadable").count - 1, 2)
        XCTAssertEqual(delegate.components(separatedBy: "resolveUnlock").count - 1, 2)
        let journal = try String(
            contentsOf: StringLiteralGrepSupport.worktreeRoot().appendingPathComponent("Sources/Portal/InAppJournalView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(journal.contains("NoticeJournalSurface.attach"))
        XCTAssertTrue(journal.contains("NoticeJournalSurface.detach"))
        let runtime = try String(contentsOf: root.appendingPathComponent("NoticeLiveRuntime.swift"), encoding: .utf8)
        XCTAssertTrue(runtime.contains("matched(id, budget: NoticeJournalSurface.foregroundBudget)"))
        XCTAssertTrue(runtime.contains("await NoticeJournalSurface.matched(id)"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: StringLiteralGrepSupport.worktreeRoot()
                .appendingPathComponent("Sources/Push/NoticeLiveColdTapStandIn.swift").path
        ))
    }

    @MainActor
    func testResolvedLocalNoticeDoesNotAssignARoute() {
        let state = PendingNotificationRouteState()
        state.route = .today
        state.accept(
            NoticeIntake(fingerprint: self.idA, open: .notice(id: self.idA), heldEnvelope: nil),
            pairingGeneration: 7,
            fingerprint: "pairing-fingerprint"
        )
        XCTAssertEqual(state.route, .today)
        XCTAssertEqual(state.notice?.open, .notice(id: self.idA))
        XCTAssertEqual(state.notice?.fingerprint, self.idA)
        XCTAssertEqual(state.notice?.pairingGeneration, 7)
        XCTAssertEqual(state.notice?.pairingFingerprint, "pairing-fingerprint")
        state.accept(
            NoticeIntake(fingerprint: "forged", open: .legacy(path: "/app/health"), heldEnvelope: nil),
            pairingGeneration: 7,
            fingerprint: "pairing-fingerprint"
        )
        XCTAssertEqual(state.route, .today)
        XCTAssertEqual(state.notice?.fingerprint, "forged")
        XCTAssertEqual(state.notice?.open, .legacy(path: "/app/health"))
    }

    func testExtensionDoesNotLinkTheDecider() throws {
        let root = StringLiteralGrepSupport.worktreeRoot()
        for relative in [
            "Sources/Push/PushEnvelope.swift",
            "Sources/Push/PushKeyStore.swift",
            "Sources/Push/PushMessages.swift",
            "Sources/Push/PushCatalogContract.swift",
            "Sources/Push/PushPresentation.swift",
        ] {
            let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
            XCTAssertFalse(text.contains("import SolstoneMobile"), relative)
            XCTAssertFalse(text.contains("solstone_notice_decide"), relative)
        }
        let yml = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let start = try XCTUnwrap(yml.range(of: "  SolstoneNotificationService:\n"))
        let end = try XCTUnwrap(yml.range(of: "  SolstoneShareExtension:\n"))
        let section = yml[start.lowerBound..<end.lowerBound]
        XCTAssertFalse(section.contains("NoticeLive"))
        XCTAssertFalse(section.contains("SolstoneMobile"))
    }

    func testProbeTreatsABooleanVersionAsUnsupported() {
        let body = try? JSONSerialization.data(withJSONObject: ["protocol_version": true])
        XCTAssertEqual(NoticeLiveProbe.classify(transportFailed: false, status: 200, body: body), .unsupported)
        XCTAssertEqual(NoticeLiveProbe.classify(transportFailed: true, status: 200, body: body), .offline)
        XCTAssertEqual(NoticeLiveProbe.classify(transportFailed: false, status: 500, body: body), .offline)
        XCTAssertEqual(NoticeLiveProbe.classify(transportFailed: false, status: 423, body: body), .locked)
        let locked = try? JSONSerialization.data(withJSONObject: ["reason_code": "journal_locked"])
        XCTAssertEqual(NoticeLiveProbe.classify(transportFailed: false, status: 401, body: locked), .locked)
        XCTAssertNil(NoticeLiveDocuments.changesPath(generation: "NOPE", since: 0, wait: 0))
    }

    func testJSONSerializationNumericZeroOneAndBooleansNeverConfuse() throws {
        let validList = Data(#"{"protocol_version":1,"generation":"\#(self.generation)","revision":0,"sealed_notice_links":true,"items":[]}"#.utf8)
        let listObj = try XCTUnwrap(JSONSerialization.jsonObject(with: validList) as? [String: Any])
        XCTAssertEqual(NoticeLiveProbe.int(listObj["protocol_version"]), 1)
        XCTAssertEqual(NoticeLiveProbe.u64(listObj["revision"]), 0)
        XCTAssertEqual(NoticeLiveProbe.bool(listObj["sealed_notice_links"]), true)
        XCTAssertTrue(NoticeLiveProbe.flag(listObj["sealed_notice_links"]))
        XCTAssertEqual(NoticeLiveProbe.classify(transportFailed: false, status: 200, body: validList), .supported)
        let parsedList = try XCTUnwrap(NoticeLiveDocuments.list(validList))
        XCTAssertEqual(parsedList.revision, 0)
        XCTAssertTrue(parsedList.links)

        let boolNumbers = Data(#"{"v_true":true,"v_false":false,"n_one":1,"n_zero":0,"n_float":1.5,"n_neg":-1,"s_true":"true"}"#.utf8)
        let mixed = try XCTUnwrap(JSONSerialization.jsonObject(with: boolNumbers) as? [String: Any])
        XCTAssertNil(NoticeLiveProbe.int(mixed["v_true"]))
        XCTAssertNil(NoticeLiveProbe.int(mixed["v_false"]))
        XCTAssertNil(NoticeLiveProbe.int(mixed["n_float"]))
        XCTAssertEqual(NoticeLiveProbe.int(mixed["n_one"]), 1)
        XCTAssertEqual(NoticeLiveProbe.int(mixed["n_zero"]), 0)
        XCTAssertNil(NoticeLiveProbe.u64(mixed["v_true"]))
        XCTAssertNil(NoticeLiveProbe.u64(mixed["v_false"]))
        XCTAssertNil(NoticeLiveProbe.u64(mixed["n_float"]))
        XCTAssertNil(NoticeLiveProbe.u64(mixed["n_neg"]))
        XCTAssertEqual(NoticeLiveProbe.u64(mixed["n_one"]), 1)
        XCTAssertEqual(NoticeLiveProbe.u64(mixed["n_zero"]), 0)
        XCTAssertNil(NoticeLiveProbe.bool(mixed["n_one"]))
        XCTAssertNil(NoticeLiveProbe.bool(mixed["n_zero"]))
        XCTAssertNil(NoticeLiveProbe.bool(mixed["s_true"]))
        XCTAssertFalse(NoticeLiveProbe.flag(mixed["n_one"]))
        XCTAssertFalse(NoticeLiveProbe.flag(mixed["n_zero"]))
        XCTAssertFalse(NoticeLiveProbe.flag(mixed["s_true"]))
        XCTAssertEqual(NoticeLiveProbe.bool(mixed["v_true"]), true)
        XCTAssertEqual(NoticeLiveProbe.bool(mixed["v_false"]), false)

        let numericFlagsChanges = Data(#"{"protocol_version":1,"generation":"\#(self.generation)","revision":2,"reset":1,"sealed_notice_links":1,"items":[{"id":"\#(self.idA)","revision":2,"op":"upsert","alert":1}]}"#.utf8)
        let parsedChanges = try XCTUnwrap(NoticeLiveDocuments.changes(numericFlagsChanges))
        XCTAssertFalse(parsedChanges.reset)
        XCTAssertFalse(parsedChanges.links)
        XCTAssertEqual(parsedChanges.items.first?.alert, false)

        let numericReadDetail = Data(#"{"protocol_version":1,"generation":"\#(self.generation)","item":{"id":"\#(self.idA)","revision":2,"state":"event","read":1,"title":"T","body":"B"}}"#.utf8)
        XCTAssertNil(NoticeLiveDocuments.detail(numericReadDetail))

        let validDetail = Data(#"{"protocol_version":1,"generation":"\#(self.generation)","item":{"id":"\#(self.idA)","revision":0,"state":"event","read":false,"title":"T","body":"B"}}"#.utf8)
        let detail = try XCTUnwrap(NoticeLiveDocuments.detail(validDetail))
        XCTAssertEqual(detail.generation, self.generation)
        XCTAssertEqual(detail.revision, 0)
        XCTAssertFalse(detail.read)
    }

    func testWaitForHoldBoundsOnEarlyUnsupportedExitAndTimeout() async {
        let unsupported = self.rig()
        await unsupported.loop.setHoldBeforeApply(true)
        unsupported.transport.enqueueHTTP(self.http([:], status: 404))
        let startExit = ContinuousClock.now
        await unsupported.loop.notePort(port: 9, pairing: 7, consent: self.on)
        let exitHeld = await unsupported.loop.waitForHold(count: 1, timeout: .seconds(5))
        XCTAssertFalse(exitHeld)
        XCTAssertLessThan(ContinuousClock.now - startExit, .seconds(2))

        let stalled = self.rig()
        await stalled.loop.setHoldBeforeApply(true)
        let startTimeout = ContinuousClock.now
        await stalled.loop.notePort(port: 9, pairing: 7, consent: self.on)
        let timeoutHeld = await stalled.loop.waitForHold(count: 1, timeout: .milliseconds(150))
        XCTAssertFalse(timeoutHeld)
        XCTAssertLessThan(ContinuousClock.now - startTimeout, .seconds(2))
    }

    func testUnsupportedJournal404HTMLProbesOnceWithoutSleepOrReprobeOnSamePort() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(NoticeLiveHTTP(status: 404, body: Data("<html>404 Not Found</html>".utf8)))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { await rig.loop.isUnsupported() }
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        XCTAssertEqual(rig.transport.snapshot().map(\.path), ["/api/notifications?limit=1"])
        XCTAssertTrue(rig.clock.sleepsSnapshot().isEmpty)
    }

    func testDetailGenerationMismatchHoldsCursorWithoutPosting() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(
            self.idA,
            revision: 2,
            title: "WrongGen",
            generation: self.otherGeneration
        )))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        let revision = await rig.loop.feedRevision()
        XCTAssertEqual(revision, 1)
    }

    func testAsleepAPNsAlertIsClearedOnReconnectAndCancelAndNotDoublePosted() async {
        let rig = self.rig(blob: self.blob([], feed: 4))
        rig.poster.seed(NoticeLiveOSItem(identifier: "apns-a", verifiedNoticeID: self.idA, category: "", liveActivity: false))
        rig.poster.seed(NoticeLiveOSItem(identifier: "apns-b", verifiedNoticeID: self.idB, category: "", liveActivity: false))
        rig.poster.seed(NoticeLiveOSItem(identifier: "sources-1", verifiedNoticeID: nil, category: "SOLSTONE_SOURCES", liveActivity: false))
        rig.poster.seed(NoticeLiveOSItem(identifier: "activity-a", verifiedNoticeID: self.idA, category: "", liveActivity: true))
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(
            revision: 10,
            ids: [self.idA],
            reads: [self.idA: true]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 1, read: false)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 11,
            items: [self.upsert(self.idB, revision: 11, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 11, title: "DupB", read: false)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 12,
            items: [self.cancel(self.idB, revision: 12)]
        )))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 8)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        let removed = rig.removedIDs()
        XCTAssertTrue(removed.contains("apns-a"))
        XCTAssertTrue(removed.contains("apns-b"))
        XCTAssertFalse(removed.contains("sources-1"))
        XCTAssertFalse(removed.contains("activity-a"))

        // Unrecorded asleep sealed delivery stays up when interruption is merely off.
        let offRig = self.rig(blob: self.blob([], feed: 1))
        offRig.poster.seed(NoticeLiveOSItem(identifier: "apns-off", verifiedNoticeID: self.idA, category: "", liveActivity: false))
        offRig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        offRig.transport.enqueueHTTP(self.http(self.readyObject()))
        offRig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, ids: [self.idA])))
        offRig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        offRig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, read: false)))
        await offRig.loop.notePort(
            port: 9,
            pairing: 7,
            consent: NoticeLiveConsent(ownerEnabled: false, authorization: .authorized)
        )
        await self.started(offRig, 6)
        XCTAssertFalse(offRig.removedIDs().contains("apns-off"))
        XCTAssertTrue(offRig.poster.postsSnapshot().isEmpty)

        // Generation switch clears asleep APNs alerts from the replaced journal.
        let switchRig = self.rig(blob: self.blob([], feed: 2))
        switchRig.poster.seed(NoticeLiveOSItem(identifier: "apns-old", verifiedNoticeID: self.idA, category: "", liveActivity: false))
        switchRig.transport.enqueueHTTP(self.http(self.listObject(ids: [], generation: self.otherGeneration)))
        switchRig.transport.enqueueHTTP(self.http(self.readyObject()))
        switchRig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1, generation: self.otherGeneration)))
        await switchRig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(switchRig, 4)
        XCTAssertTrue(switchRig.removedIDs().contains("apns-old"))
    }

    @MainActor
    func testProductionRuntimeBothArrivalOrdersAndSelectiveCancel() async throws {
        let key = Data(0..<32)
        let ownerID = UUID()
        let token = NoticeLiveID.pairingToken(ownerID: ownerID, credentialCID: "pair-fp-1")
        XCTAssertNotEqual(token, 0)
        let transport = ScriptedTransport()
        let poster = ScriptedPoster()
        let store = NoticeLiveMemoryStore(load: .readable(.empty(pairing: 0)))
        let clock = ScriptedClock()
        let runtime = NoticeLiveRuntime(
            store: store,
            transport: transport,
            poster: poster,
            clock: clock,
            key: { key },
            relevant: { _ in false },
            suppress: { _ in false },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(token: token, pairingGeneration: 0, fingerprint: "pair-fp-1") },
            deliverNotice: { _, _, _ in }
        )
        let router = NotificationTapRouter(
            isPaired: { true },
            onRoute: { _ in },
            onNotice: { _ in },
            retainColdTap: { identifier, userInfo in runtime.retainColdTap(identifier: identifier, userInfo: userInfo) },
            presentForeground: { category, identifier, userInfo in
                await runtime.presentationOptions(category: category, identifier: identifier, userInfo: userInfo)
            }
        )
        poster.seed(NoticeLiveOSItem(identifier: "sources-1", verifiedNoticeID: nil, category: "SOLSTONE_SOURCES", liveActivity: false))
        poster.seed(NoticeLiveOSItem(identifier: "activity-a", verifiedNoticeID: self.idA, category: "", liveActivity: true))

        // Order 1: live A arrives first, then authenticated sealed A arrives in foreground -> one alert.
        transport.enqueueHTTP(self.http(self.listObject()))
        transport.enqueueHTTP(self.http(self.readyObject()))
        transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "LiveA")))
        runtime.noteTunnel(port: 9, pairing: token, consent: self.on)
        await self.until { poster.postsSnapshot().count == 1 && transport.snapshot().count >= 6 }
        let liveID = try XCTUnwrap(poster.postsSnapshot().first?.identifier)
        let sealedA = try Self.sealEnvelope(open: "/app/notifications/\(self.idA)", key: key)
        let afterLive = await router.resolveForegroundPresentation(
            category: "",
            identifier: "remote-a",
            userInfo: ["e": sealedA]
        )
        XCTAssertTrue(afterLive.isEmpty)

        // Order 2: authenticated sealed B arrives first, then live B arrives -> one alert.
        let sealedB = try Self.sealEnvelope(open: "/app/notifications/\(self.idB)", key: key)
        let beforeLive = await router.resolveForegroundPresentation(
            category: "",
            identifier: "remote-b",
            userInfo: ["e": sealedB]
        )
        XCTAssertTrue(beforeLive.contains(.banner))
        XCTAssertTrue(beforeLive.contains(.list))
        XCTAssertTrue(beforeLive.contains(.sound))
        transport.enqueueHTTP(self.http(self.changesObject(
            revision: 3,
            items: [self.upsert(self.idB, revision: 3, alert: true)]
        )))
        transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 3, title: "LiveB")))
        await self.until { transport.snapshot().count >= 8 }
        XCTAssertEqual(poster.postsSnapshot().count, 1)

        // Cancel A removes only A; B, SOLSTONE_SOURCES, and Live Activity stay.
        transport.enqueueHTTP(self.http(self.changesObject(
            revision: 4,
            items: [self.cancel(self.idA, revision: 4)]
        )))
        await self.until { Set(poster.removedSnapshot().flatMap { $0 }).contains(liveID) }
        let removed = Set(poster.removedSnapshot().flatMap { $0 })
        XCTAssertTrue(removed.contains(liveID))
        XCTAssertFalse(removed.contains("remote-b"))
        XCTAssertFalse(removed.contains("sources-1"))
        XCTAssertFalse(removed.contains("activity-a"))

        // Legacy source and observer categories keep banners.
        let sourcesOpt = await router.resolveForegroundPresentation(category: "SOLSTONE_SOURCES", identifier: "s1", userInfo: [:])
        XCTAssertTrue(sourcesOpt.contains(.banner))
        let observerOpt = await router.resolveForegroundPresentation(
            category: "SOLSTONE_OBSERVER_ACTIVITY_REARM",
            identifier: "o1",
            userInfo: [:]
        )
        XCTAssertTrue(observerOpt.contains(.banner))
    }

    @MainActor
    func testProductionRuntimeColdLockedLocalTapOpensAfterUnlockWithZeroPairingGenerationAndBackDoesNotReplay() throws {
        let ownerID = UUID()
        let token = NoticeLiveID.pairingToken(ownerID: ownerID, credentialCID: "pair-fp-1")
        let identifier = "solstone.notice.\(self.idA)"
        let storedBlob = NoticeLiveBlob(
            pairingGeneration: token,
            journalGeneration: self.generation,
            feedRevision: 3,
            references: [
                NoticeLiveReference(
                    pairingGeneration: token,
                    journalGeneration: self.generation,
                    id: self.idA,
                    feedRevision: 3,
                    settled: true,
                    wasRead: false,
                    osIdentifier: identifier
                ),
            ]
        )
        let store = NoticeLiveMemoryStore(load: .readable(storedBlob))
        store.setUnreadable()
        let (selectionStore, _) = NoticeSelectionStore.memory()
        let pendingRoute = PendingNotificationRouteState(selectionStore: selectionStore)
        pendingRoute.route = .today
        pendingRoute.reportShell(id: "scene-1", active: true, key: true)
        let pairingState = PairingSnapshotBox(NoticeLiveRuntime.PairingSnapshot(token: 0, pairingGeneration: 0, fingerprint: nil))
        let runtime = NoticeLiveRuntime(
            store: store,
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { nil },
            relevant: { _ in false },
            suppress: { _ in false },
            pairingProvider: { pairingState.get() },
            deliverNotice: { id, generation, fingerprint in
                let intake = NoticeIntake(fingerprint: id, open: .notice(id: id), heldEnvelope: nil)
                pendingRoute.accept(intake, pairingGeneration: generation, fingerprint: fingerprint)
            }
        )
        let router = NotificationTapRouter(
            isPaired: { true },
            onRoute: { pendingRoute.route = $0 },
            onNotice: { _ in XCTFail("local tap must not enter onNotice via raw payload") },
            retainColdTap: { id, info in runtime.retainColdTap(identifier: id, userInfo: info) }
        )

        // Cold locked tap with forged payload is retained without touching pendingRoute.
        router.intake(
            identifier: identifier,
            action: "default",
            deliveredAt: 1,
            categoryId: "",
            userInfo: ["solstone.open": "/app/notifications/\(self.idB)", "id": self.idB],
            title: "Forged"
        )
        XCTAssertEqual(pendingRoute.route, .today)
        XCTAssertNil(pendingRoute.notice)

        // Unlock: pairingGeneration is 0 (normal cold relaunch), fingerprint & token match.
        store.setLoad(.readable(storedBlob))
        pairingState.set(NoticeLiveRuntime.PairingSnapshot(token: token, pairingGeneration: 0, fingerprint: "pair-fp-1"))
        runtime.storeBecameReadable()
        pendingRoute.resolveUnlock(gate: .paired(generation: 0, fingerprint: "pair-fp-1"))

        XCTAssertEqual(pendingRoute.route, .today)
        XCTAssertEqual(pendingRoute.notice?.open, .notice(id: self.idA))
        XCTAssertEqual(pendingRoute.notice?.pairingGeneration, 0)
        XCTAssertEqual(pendingRoute.notice?.pairingFingerprint, "pair-fp-1")

        // Ready probe -> selection readback -> Back does not replay after restart.
        let intent = try XCTUnwrap(pendingRoute.notice?.intent)
        pendingRoute.noteProbe(intent: intent, list: .supported, ready: .supported)
        XCTAssertEqual(pendingRoute.notice?.destination, .url("/app/notifications/\(self.idA)", limitation: nil))
        XCTAssertTrue(pendingRoute.consume(
            NoticeSelection(v: 1, intent: intent, id: self.idA),
            sceneID: "scene-1",
            covered: false
        ))
        XCTAssertNil(pendingRoute.notice)
        let relaunched = PendingNotificationRouteState(selectionStore: selectionStore)
        relaunched.resolveUnlock(gate: .paired(generation: 0, fingerprint: "pair-fp-1"))
        XCTAssertNil(relaunched.notice)
    }

    @MainActor
    func testNoticeJournalSurfaceRespectsLiveDashboardAdmission() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        let webView = WKWebView(frame: .zero)
        let unlocked = DashboardAdmission(preference: preference)
        NoticeJournalSurface.attach(webView, admission: unlocked)
        defer { NoticeJournalSurface.detach(webView) }
        // Unmounted webView (window == nil) is not on screen and must not suppress.
        XCTAssertFalse(NoticeJournalSurface.allowsSample(page: webView, admission: unlocked, appState: .active))

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.isHidden = false
        window.addSubview(webView)
        XCTAssertTrue(NoticeJournalSurface.allowsSample(page: webView, admission: unlocked, appState: .active))
        XCTAssertFalse(NoticeJournalSurface.allowsSample(page: webView, admission: unlocked, appState: .background))

        window.isHidden = true
        XCTAssertFalse(NoticeJournalSurface.allowsSample(page: webView, admission: unlocked, appState: .active))
        window.isHidden = false

        await preference.setEnabled(true)
        let locked = DashboardAdmission(preference: preference)
        NoticeJournalSurface.attach(webView, admission: locked)
        XCTAssertTrue(locked.covered)
        XCTAssertFalse(NoticeJournalSurface.allowsSample(page: webView, admission: locked, appState: .active))
    }

    func testKeychainStoreUpdatesInPlaceAndPreservesExistingBlobOnWriteFailure() {
        let box = KeychainSeamBox()
        let store = NoticeLiveKeychainStore(seam: box.seam)
        let first = self.blob([self.reference(self.idA, os: "os-a", settled: true)], feed: 3)
        XCTAssertEqual(store.save(first), .saved(evicted: []))
        XCTAssertEqual(box.deleteCount(), 0)
        XCTAssertEqual(store.token(), 1)
        XCTAssertEqual(store.load(), .readable(first))

        // Updating in place uses SecItemUpdate and never deletes.
        let second = self.blob([self.reference(self.idB, os: "os-b", settled: true)], feed: 5)
        XCTAssertEqual(store.save(second), .saved(evicted: []))
        XCTAssertEqual(box.deleteCount(), 0)
        XCTAssertEqual(store.token(), 2)
        XCTAssertEqual(store.load(), .readable(second))

        // Failed update leaves previous durable blob intact and does not bump token.
        box.setNextUpdateStatus(errSecInteractionNotAllowed)
        let third = self.blob([], feed: 9)
        XCTAssertEqual(store.save(third), .failed)
        XCTAssertEqual(box.deleteCount(), 0)
        XCTAssertEqual(store.token(), 2)
        XCTAssertEqual(store.load(), .readable(second))

        // Corrupt bytes on errSecSuccess recover to empty readable blob so next save overwrites in place.
        box.setRawStored(Data("not-json".utf8))
        XCTAssertEqual(store.load(), .readable(.empty(pairing: 0)))
        XCTAssertEqual(store.save(first), .saved(evicted: []))
        XCTAssertEqual(store.load(), .readable(first))
    }

    func testPersistFailureDoesNotAdvanceCursor() async throws {
        // Save failure on catchUp keeps feedRevision at 0, keeps needsSnapshot true, and never posts.
        let rig = self.rig()
        rig.store.setFailSaves(true)
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 4)
        let catchUpRevision = await rig.loop.feedRevision()
        XCTAssertEqual(catchUpRevision, 0)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
        XCTAssertEqual(rig.transport.snapshot().last?.path, "/api/notifications?limit=1")

        // Save failure during apply withdraws any newly posted alert and holds the cursor.
        let applyRig = self.rig()
        applyRig.transport.enqueueHTTP(self.http(self.listObject()))
        applyRig.transport.enqueueHTTP(self.http(self.readyObject()))
        applyRig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        await applyRig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(applyRig, 4)
        applyRig.store.setFailSaves(true)
        applyRig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        applyRig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "Unpersisted")))
        await self.started(applyRig, 6)
        let applyRevision = await applyRig.loop.feedRevision()
        XCTAssertEqual(applyRevision, 1)
        let posted = try XCTUnwrap(applyRig.poster.postsSnapshot().first)
        XCTAssertTrue(applyRig.removedIDs().contains(posted.identifier))
    }

    func testNotePortBeforeUnlockHandlesEmptyAndStalePairingBlobs() async {
        // Case 1: first install (.empty(pairing: 0)) after notePort started while unreadable.
        let emptyStore = NoticeLiveMemoryStore(load: .unreadable)
        let emptyTransport = ScriptedTransport()
        let emptyPoster = ScriptedPoster()
        let emptyLoop = NoticeLiveLoop(
            transport: emptyTransport,
            poster: emptyPoster,
            store: emptyStore,
            clock: ScriptedClock(),
            consent: self.on
        )
        await emptyLoop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { emptyTransport.snapshot().count >= 1 }
        emptyStore.setLoad(.readable(.empty(pairing: 0)))
        await emptyLoop.storeBecameReadable()
        emptyTransport.enqueueHTTP(self.http(self.listObject()))
        emptyTransport.enqueueHTTP(self.http(self.readyObject()))
        emptyTransport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        emptyTransport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        emptyTransport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "FirstInstall")))
        await self.until { emptyPoster.postsSnapshot().count == 1 }
        XCTAssertEqual(emptyPoster.postsSnapshot().map(\.title), ["FirstInstall"])
        let emptyPairing = await emptyLoop.pairingGeneration()
        XCTAssertEqual(emptyPairing, 7)

        // Case 2: re-pair before unlock (stored blob has old pairing 6, active is 7).
        let staleBlob = NoticeLiveBlob(
            pairingGeneration: 6,
            journalGeneration: self.generation,
            feedRevision: 9,
            references: [
                NoticeLiveReference(
                    pairingGeneration: 6,
                    journalGeneration: self.generation,
                    id: self.idA,
                    feedRevision: 9,
                    settled: true,
                    wasRead: false,
                    osIdentifier: "os-stale-6"
                ),
            ]
        )
        let staleStore = NoticeLiveMemoryStore(load: .unreadable)
        let staleTransport = ScriptedTransport()
        let stalePoster = ScriptedPoster()
        let staleLoop = NoticeLiveLoop(
            transport: staleTransport,
            poster: stalePoster,
            store: staleStore,
            clock: ScriptedClock(),
            consent: self.on
        )
        await staleLoop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { staleTransport.snapshot().count >= 1 }
        staleStore.setLoad(.readable(staleBlob))
        await staleLoop.storeBecameReadable()
        XCTAssertTrue(Set(stalePoster.removedSnapshot().flatMap { $0 }).contains("os-stale-6"))
        let stalePairing = await staleLoop.pairingGeneration()
        XCTAssertEqual(stalePairing, 7)
    }

    func testSnapshotRowWithAlertTrueDoesNotInterruptLater() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 5, ids: [self.idA])))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 6,
            items: [self.upsert(self.idA, revision: 6, alert: true)]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 6, title: "AlreadyOnSnapshot")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 6)
        XCTAssertTrue(rig.poster.postsSnapshot().isEmpty)
    }

    func testOfflineOwnerOffStillClearsRecordedLocalAlert() async {
        let rig = self.rig(blob: self.blob([self.reference(self.idA, os: "os-local-a", settled: true)], feed: 2))
        rig.poster.seed(NoticeLiveOSItem(identifier: "apns-unrecorded", verifiedNoticeID: self.idB, category: "", liveActivity: false))
        await rig.loop.notePort(
            port: nil,
            pairing: 7,
            consent: NoticeLiveConsent(ownerEnabled: false, authorization: .authorized)
        )
        XCTAssertTrue(rig.removedIDs().contains("os-local-a"))
        XCTAssertFalse(rig.removedIDs().contains("apns-unrecorded"))
    }

    func testMixedBodyDoesNotPromoteUnsettledAlertFalseItem() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        // Both idB (alert: false) and idA (alert: true) are brand-new unsettled notices;
        // per-item alert=false stays quiet.
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [
                self.upsert(self.idB, revision: 2, alert: false),
                self.upsert(self.idA, revision: 2, alert: true),
            ]
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idB, revision: 2, title: "QuietNew")))
        rig.transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "LoudNew")))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 7)
        XCTAssertEqual(rig.poster.postsSnapshot().map(\.title), ["LoudNew"])
    }

    @MainActor
    func testUnresolvedLocalNoticeTapIsDroppedInsteadOfRoutingToToday() async {
        let store = NoticeLiveMemoryStore(load: .readable(self.blob([self.reference(self.idA, os: "solstone.notice.\(self.idA)", settled: true)])))
        let opening = NoticeLiveOpening(store: store, pairing: 8, journal: self.otherGeneration) { _ in
            XCTFail("stale local tap must not open")
        }
        let routeCalls = SampleLog()
        let noticeCalls = SampleLog()
        let router = NotificationTapRouter(
            isPaired: { true },
            onRoute: { route in routeCalls.add(route.logLabel) },
            onNotice: { intake in noticeCalls.add(intake.fingerprint) },
            retainColdTap: { identifier, userInfo in opening.retain(identifier: identifier, userInfo: userInfo) }
        )
        // Stale post-re-pair local notice identifier
        router.intake(
            identifier: "solstone.notice.\(self.idA)",
            action: "default",
            deliveredAt: 1,
            categoryId: NoticeLivePresenter.noticeCategory,
            userInfo: ["solstone.open": "/app/notifications/\(self.idA)"],
            title: "Stale"
        )
        // Unknown local notice identifier
        router.intake(
            identifier: "solstone.notice.\(self.idB)",
            action: "default",
            deliveredAt: 1,
            categoryId: "",
            userInfo: [:],
            title: "Unknown"
        )
        // SOLSTONE_NOTICE category without sealed envelope
        router.intake(
            identifier: "unlisted-local-id",
            action: "default",
            deliveredAt: 1,
            categoryId: NoticeLivePresenter.noticeCategory,
            userInfo: [:],
            title: "CategoryOnly"
        )
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(routeCalls.snapshot().isEmpty)
        XCTAssertTrue(noticeCalls.snapshot().isEmpty)
    }

    @MainActor
    func testPresentationOptionsResolvesAuthorizationBeforeRefreshCompletes() async throws {
        let key = Data(0..<32)
        let token = NoticeLiveID.pairingToken(ownerID: UUID(), credentialCID: "pair-early-seal")
        let runtime = NoticeLiveRuntime(
            store: NoticeLiveMemoryStore(load: .readable(.empty(pairing: 0))),
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { key },
            relevant: { _ in false },
            suppress: { _ in false },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(token: token, pairingGeneration: 0, fingerprint: "pair-early-seal") },
            authorizationProvider: { .authorized },
            deliverNotice: { _, _, _ in }
        )
        // Startup sync sets ownerEnabled = true before async permission refresh completes (.notDetermined).
        // Calling presentationOptions immediately without pre-waiting must flush noteTunnel and banner cleanly.
        runtime.noteTunnel(port: nil, pairing: token, consent: NoticeLiveConsent(ownerEnabled: true, authorization: .notDetermined))
        let sealed = try Self.sealEnvelope(open: "/app/notifications/\(self.idA)", key: key)
        let options = await runtime.presentationOptions(category: "", identifier: "remote-early", userInfo: ["e": sealed])
        XCTAssertTrue(options.contains(.banner))
        XCTAssertTrue(options.contains(.list))
        XCTAssertTrue(options.contains(.sound))

        // After a locked launch (.unreadable) followed by unlock with ownerEnabled == false,
        // presentationOptions reloads the persisted pairing instead of bypassing deliverSealed.
        let lockedBlob = NoticeLiveBlob(
            pairingGeneration: token,
            journalGeneration: self.generation,
            feedRevision: 3,
            references: []
        )
        let lockedStore = NoticeLiveMemoryStore(load: .unreadable)
        let lockedRuntime = NoticeLiveRuntime(
            store: lockedStore,
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { key },
            relevant: { _ in false },
            suppress: { _ in false },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(token: token, pairingGeneration: 0, fingerprint: "pair-early-seal") },
            authorizationProvider: { .authorized },
            deliverNotice: { _, _, _ in }
        )
        lockedStore.setLoad(.readable(lockedBlob))
        let suppressed = await lockedRuntime.presentationOptions(category: "", identifier: "remote-off", userInfo: ["e": sealed])
        XCTAssertTrue(suppressed.isEmpty)
    }

    func testNoticeProbePreservesStatusCodeWhenBodyIsTruncated() async {
        let stub = StubProbeClient { path in
            if path.contains("/api/notifications") {
                return (nil, 404, true)
            }
            return (nil, 200, true)
        }
        let result = await NoticeProbe.classify(port: 8474, client: stub)
        XCTAssertEqual(result.list, .unsupported)
        XCTAssertEqual(result.ready, .offline)
        XCTAssertNil(result.unread)
        XCTAssertEqual(result.listStatus, 404)

        let malformedStub = StubProbeClient { _ in (Data("{}".utf8), 200, false) }
        let malformed = await NoticeProbe.classify(port: 8474, client: malformedStub)
        XCTAssertEqual(malformed.list, .unsupported)
        XCTAssertEqual(malformed.listStatus, 200)
        XCTAssertEqual(
            NoticeRecovery.testMode(
                ownerEnabled: true,
                permissionDenied: false,
                paired: true,
                registered: true,
                historyLead: .older,
                listProbe: malformed.list,
                readyProbe: malformed.ready,
                listStatus: malformed.listStatus
            ),
            .none
        )
    }

    @MainActor
    func testRepairWithEmptyJournalRejectsStaleColdTapOnUnlock() {
        let token1 = NoticeLiveID.pairingToken(ownerID: UUID(), credentialCID: "pair-old")
        let token2 = NoticeLiveID.pairingToken(ownerID: UUID(), credentialCID: "pair-new")
        XCTAssertNotEqual(token1, token2)
        let identifier = "solstone.notice.\(self.idA)"
        let oldBlob = NoticeLiveBlob(
            pairingGeneration: token1,
            journalGeneration: self.generation,
            feedRevision: 3,
            references: [
                NoticeLiveReference(
                    pairingGeneration: token1,
                    journalGeneration: self.generation,
                    id: self.idA,
                    feedRevision: 3,
                    settled: true,
                    wasRead: false,
                    osIdentifier: identifier
                ),
            ]
        )
        let store = NoticeLiveMemoryStore(load: .readable(oldBlob))
        store.setUnreadable()
        let delivered = SampleLog()
        let pairingState = PairingSnapshotBox(NoticeLiveRuntime.PairingSnapshot(token: 0, pairingGeneration: 0, fingerprint: nil))
        let runtime = NoticeLiveRuntime(
            store: store,
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { nil },
            relevant: { _ in false },
            suppress: { _ in false },
            pairingProvider: { pairingState.get() },
            deliverNotice: { id, _, _ in delivered.add(id) }
        )
        XCTAssertTrue(runtime.retainColdTap(identifier: identifier, userInfo: [:]))
        // Device unlocks under a new pairing (token2) with empty journal before connect.
        store.setLoad(.readable(oldBlob))
        pairingState.set(NoticeLiveRuntime.PairingSnapshot(token: token2, pairingGeneration: 1, fingerprint: "pair-new"))
        runtime.storeBecameReadable()
        XCTAssertTrue(delivered.snapshot().isEmpty)
    }

    func testRepeatTapOfReadableLocalNoticeStillDeliversToOpener() {
        let identifier = "solstone.notice.\(self.idA)"
        let stored = self.blob([self.reference(self.idA, os: identifier, settled: true)])
        let memory = NoticeLiveMemoryStore(load: .readable(stored))
        let opened = SampleLog()
        let opening = NoticeLiveOpening(store: memory, pairing: 7, journal: self.generation) { opened.add($0) }
        XCTAssertTrue(opening.retain(identifier: identifier, userInfo: [:]))
        XCTAssertTrue(opening.retain(identifier: identifier, userInfo: [:]))
        XCTAssertEqual(opened.snapshot(), [self.idA, self.idA])
    }

    func testNoteTunnelSerializesBurstUpdatesToLatestState() async {
        let token = NoticeLiveID.pairingToken(ownerID: UUID(), credentialCID: "pair-burst")
        let transport = ScriptedTransport()
        let poster = ScriptedPoster()
        let store = NoticeLiveMemoryStore(load: .readable(.empty(pairing: 0)))
        let runtime = NoticeLiveRuntime(
            store: store,
            transport: transport,
            poster: poster,
            clock: ScriptedClock(),
            key: { nil },
            relevant: { _ in false },
            suppress: { _ in false },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(token: token, pairingGeneration: 0, fingerprint: "pair-burst") },
            deliverNotice: { _, _, _ in }
        )
        transport.enqueueHTTP(self.http(self.listObject()))
        transport.enqueueHTTP(self.http(self.readyObject()))
        transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(self.idA, revision: 2, alert: true)]
        )))
        transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 2, title: "AfterBurst")))
        // Rapid burst: connect -> disconnect -> reconnect with authorized consent.
        runtime.noteTunnel(port: 9, pairing: token, consent: NoticeLiveConsent(ownerEnabled: true, authorization: .notDetermined))
        runtime.noteTunnel(port: nil, pairing: token, consent: NoticeLiveConsent(ownerEnabled: true, authorization: .notDetermined))
        runtime.noteTunnel(port: 12, pairing: token, consent: self.on)
        await self.until { poster.postsSnapshot().count == 1 }
        XCTAssertEqual(poster.postsSnapshot().map(\.title), ["AfterBurst"])
    }

    func testPairedTransportCancelWaitersCancelsInFlightSourceRequest() async {
        let client = BlockingSourceClient()
        let transport = NoticeLivePairedTransport(client: client)
        transport.setPort(9)
        let path = "/api/notifications/changes?generation=\(self.generation)&since=1&wait=25"
        let getTask = Task {
            try await transport.get(
                path: path,
                timeout: .seconds(30)
            )
        }
        await self.until { client.started() }
        transport.cancelWaiters()
        do {
            _ = try await getTask.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        await self.until { client.wasCancelled() }
        XCTAssertTrue(client.wasCancelled())
    }

    func testLockedLaunchUnreadableStoreReloadsPersistedReferencesOnUnlock() async {
        let persisted = self.blob([self.reference(self.idA, os: "os-a", revision: 5, settled: true)], feed: 5)
        let store = NoticeLiveMemoryStore(load: .unreadable)
        let transport = ScriptedTransport()
        let poster = ScriptedPoster()
        let loop = NoticeLiveLoop(
            transport: transport,
            poster: poster,
            store: store,
            clock: ScriptedClock(),
            consent: self.on
        )
        // Unlock makes the persisted blob readable while store.token() is still 0.
        store.setLoad(.readable(persisted))
        await loop.storeBecameReadable()
        transport.enqueueHTTP(self.http(self.listObject(ids: [self.idA])))
        transport.enqueueHTTP(self.http(self.readyObject()))
        transport.enqueueHTTP(self.http(self.snapshotObject(revision: 5, ids: [self.idA])))
        transport.enqueueHTTP(self.http(self.changesObject(
            revision: 6,
            items: [self.upsert(self.idA, revision: 6, alert: true)]
        )))
        transport.enqueueHTTP(self.http(self.detailObject(self.idA, revision: 6, title: "AlreadySettled")))
        await loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.until { transport.snapshot().count >= 6 }
        XCTAssertTrue(poster.postsSnapshot().isEmpty)
        if case .readable(let finalBlob) = store.load() {
            XCTAssertEqual(finalBlob.reference(id: self.idA, pairing: 7, journal: self.generation)?.osIdentifier, "os-a")
        } else {
            XCTFail("expected readable store")
        }
    }

    func testDirectPortSwitchTriggersFreshSnapshot() async {
        let rig = self.rig()
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        await rig.loop.notePort(port: 9, pairing: 7, consent: self.on)
        await self.started(rig, 4)
        await rig.loop.notePort(port: 10, pairing: 7, consent: self.on)
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 2)))
        await self.started(rig, 8)
        let calls = rig.transport.snapshot()
        XCTAssertEqual(calls.filter { $0.path.contains("limit=1") }.count, 2)
        XCTAssertEqual(calls.filter { $0.path.contains("limit=50") }.count, 2)
    }

    @MainActor
    private static func sealEnvelope(open: String, key: Data) throws -> String {
        let payload: [String: Any] = [
            "v": 1,
            "kind": "weekly",
            "title": "Title",
            "body": "Body",
            "open": open,
        ]
        var padded = try JSONSerialization.data(withJSONObject: payload)
        padded.append(0x80)
        padded.append(Data(repeating: 0x00, count: 1024 - padded.count))
        let sealed = try AES.GCM.seal(padded, using: SymmetricKey(data: key), authenticating: Data([0x01]))
        var raw = Data([0x01])
        raw.append(try XCTUnwrap(sealed.combined))
        return raw.base64URLEncodedString()
    }

    private func rig(
        blob: NoticeLiveBlob = .empty(pairing: 0),
        relevant: @escaping @Sendable (String) async -> Bool = { _ in false },
        suppress: (@Sendable (String) async -> Bool)? = nil
    ) -> LiveRig {
        LiveRig(blob: blob, relevant: relevant, suppress: suppress)
    }

    private func reference(
        _ id: String,
        os: String,
        revision: UInt64 = 1,
        settled: Bool = false,
        wasRead: Bool = false
    ) -> NoticeLiveReference {
        NoticeLiveReference(
            pairingGeneration: 7,
            journalGeneration: self.generation,
            id: id,
            feedRevision: revision,
            settled: settled,
            wasRead: wasRead,
            osIdentifier: os
        )
    }

    private func blob(_ references: [NoticeLiveReference], feed: UInt64 = 0) -> NoticeLiveBlob {
        NoticeLiveBlob(pairingGeneration: 7, journalGeneration: self.generation, feedRevision: feed, references: references)
    }

    private func http(_ object: [String: Any], status: Int = 200) -> NoticeLiveHTTP {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return NoticeLiveHTTP(status: status, body: data)
    }

    private func listObject(ids: [String] = [], generation: String? = nil) -> [String: Any] {
        [
            "protocol_version": 1,
            "generation": generation ?? self.generation,
            "revision": 0,
            "items": ids.map { ["id": $0] },
        ]
    }

    private func snapshotObject(
        revision: Int,
        ids: [String] = [],
        reads: [String: Bool] = [:],
        contentRevisions: [String: Int] = [:],
        generation: String? = nil
    ) -> [String: Any] {
        [
            "protocol_version": 1,
            "generation": generation ?? self.generation,
            "revision": revision,
            "items": ids.map { id in
                var item: [String: Any] = ["id": id, "state": "event"]
                if let read = reads[id] { item["read"] = read }
                if let content = contentRevisions[id] {
                    item["revision"] = content
                    item["attention_revision"] = content
                }
                return item
            },
        ]
    }

    private func readyObject() -> [String: Any] {
        ["protocol_version": 1]
    }

    private func changesObject(
        revision: Int,
        items: [[String: Any]],
        links: Any? = true,
        reset: Bool = false,
        generation: String? = nil
    ) -> [String: Any] {
        var object: [String: Any] = [
            "protocol_version": 1,
            "generation": generation ?? self.generation,
            "revision": revision,
            "reset": reset,
            "items": items,
        ]
        if let links {
            object["sealed_notice_links"] = links
        }
        return object
    }

    private func upsert(_ id: String, revision: Int, alert: Bool) -> [String: Any] {
        ["id": id, "revision": revision, "op": "upsert", "alert": alert]
    }

    private func cancel(_ id: String, revision: Int) -> [String: Any] {
        ["id": id, "revision": revision, "op": "cancel", "alert": false]
    }

    private func detailObject(
        _ id: String,
        revision: Int,
        title: String = "Hello",
        body: String = "There",
        read: Bool = false,
        state: String = "event",
        generation: String? = nil
    ) -> [String: Any] {
        [
            "protocol_version": 1,
            "generation": generation ?? self.generation,
            "revision": revision,
            "item": [
                "id": id,
                "revision": revision,
                "state": state,
                "read": read,
                "title": title,
                "body": body,
            ],
        ]
    }

    private func enqueueInterrupt(_ rig: LiveRig, id: String? = nil, links: Any? = true, title: String) {
        let notice = id ?? self.idA
        rig.transport.enqueueHTTP(self.http(self.listObject()))
        rig.transport.enqueueHTTP(self.http(self.readyObject()))
        rig.transport.enqueueHTTP(self.http(self.snapshotObject(revision: 1)))
        rig.transport.enqueueHTTP(self.http(self.changesObject(
            revision: 2,
            items: [self.upsert(notice, revision: 2, alert: true)],
            links: links
        )))
        rig.transport.enqueueHTTP(self.http(self.detailObject(notice, revision: 2, title: title)))
    }

    private func started(_ rig: LiveRig, _ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if rig.transport.snapshot().count >= count { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let paths = rig.transport.snapshot().map(\.path).joined(separator: " | ")
        XCTFail("timed out waiting for \(count) calls, saw \(rig.transport.snapshot().count): \(paths)", file: file, line: line)
    }

    private func until(_ probe: @Sendable () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if await probe() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition was not reached", file: file, line: line)
    }

    private static func revision(_ name: String) throws -> NoticeDecision.Revision {
        switch name {
        case "absent": .absent
        case "older": .older
        case "same": .same
        case "newer": .newer
        default: throw TestError(name: name)
        }
    }

    private static func arrival(_ name: String) throws -> NoticeDecision.Arrival {
        switch name {
        case "live": .live
        case "catch_up": .catchUp
        case "repeat": .`repeat`
        case "sealed": .sealed
        default: throw TestError(name: name)
        }
    }

    private static func disposition(_ name: String) throws -> NoticeDecision.Disposition {
        switch name {
        case "none": .none
        case "event": .event
        case "active": .active
        case "resolved": .resolved
        case "withdrawn": .withdrawn
        default: throw TestError(name: name)
        }
    }

    private static func effect(_ name: String) throws -> NoticeDecision.Effect {
        switch name {
        case "ignore": .ignore
        case "reset": .reset
        case "clear": .clear
        case "inline": .inline
        case "local": .local
        case "sealed": .sealed
        default: throw TestError(name: name)
        }
    }

    private struct TestError: Error { let name: String }
}

private final class OpeningHold: @unchecked Sendable {
    var opening: NoticeLiveOpening?
}

private final class LoopHold: @unchecked Sendable {
    var loop: NoticeLiveLoop?
}

private final class PairingSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: NoticeLiveRuntime.PairingSnapshot
    init(_ snapshot: NoticeLiveRuntime.PairingSnapshot) { self.snapshot = snapshot }
    func get() -> NoticeLiveRuntime.PairingSnapshot {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.snapshot
    }
    func set(_ snapshot: NoticeLiveRuntime.PairingSnapshot) {
        self.lock.lock()
        self.snapshot = snapshot
        self.lock.unlock()
    }
}

private final class SampleLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    func add(_ id: String) {
        self.lock.lock()
        self.ids.append(id)
        self.lock.unlock()
    }

    func snapshot() -> [String] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.ids
    }
}

private struct LiveRig: Sendable {
    let transport: ScriptedTransport
    let poster: ScriptedPoster
    let store: NoticeLiveMemoryStore
    let clock: ScriptedClock
    let loop: NoticeLiveLoop

    init(
        blob: NoticeLiveBlob,
        relevant: @escaping @Sendable (String) async -> Bool,
        suppress: (@Sendable (String) async -> Bool)? = nil
    ) {
        let transport = ScriptedTransport()
        let poster = ScriptedPoster()
        let clock = ScriptedClock()
        let store = NoticeLiveMemoryStore(load: .readable(blob))
        let minter = NoticeLiveMinter()
        self.transport = transport
        self.poster = poster
        self.store = store
        self.clock = clock
        self.loop = NoticeLiveLoop(
            transport: transport,
            poster: poster,
            store: store,
            clock: clock,
            consent: NoticeLiveConsent(ownerEnabled: true, authorization: .authorized),
            mint: { minter.next() },
            relevant: relevant,
            suppress: suppress
        )
    }

    func latest() -> NoticeLiveBlob? {
        if case .readable(let blob) = self.store.load() { return blob }
        return nil
    }

    func removedIDs() -> Set<String> {
        Set(self.poster.removedSnapshot().flatMap { $0 })
    }
}

private final class ReadyHTTP: @unchecked Sendable {
    let result: Result<NoticeLiveHTTP, Error>
    init(_ result: Result<NoticeLiveHTTP, Error>) { self.result = result }
}

private final class ScriptedTransport: NoticeLiveTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Result<NoticeLiveHTTP, Error>] = []
    private var waiters: [CheckedContinuation<NoticeLiveHTTP, Error>] = []
    private var calls: [NoticeLiveCall] = []

    func enqueue(_ result: Result<NoticeLiveHTTP, Error>) {
        self.lock.lock()
        if !self.waiters.isEmpty {
            let waiter = self.waiters.removeFirst()
            self.lock.unlock()
            waiter.resume(with: result)
            return
        }
        self.queue.append(result)
        self.lock.unlock()
    }

    func enqueueHTTP(_ http: NoticeLiveHTTP) {
        self.enqueue(.success(http))
    }

    func get(path: String, timeout: Duration) async throws -> NoticeLiveHTTP {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<NoticeLiveHTTP, Error>) in
            if let ready = self.takeOrPark(path: path, timeout: timeout, waiter: cont) {
                // Resume after this closure returns. Resuming inline keeps the
                // caller's actor inside the continuation and the loop never
                // issues the next request.
                let box = ReadyHTTP(ready)
                Task { cont.resume(with: box.result) }
            }
        }
    }

    /// The queue check and the waiter stay under one lock. A result that is already
    /// queued resumes the caller. Otherwise the continuation waits for `enqueue`.
    private func takeOrPark(
        path: String,
        timeout: Duration,
        waiter: CheckedContinuation<NoticeLiveHTTP, Error>
    ) -> Result<NoticeLiveHTTP, Error>? {
        self.lock.lock()
        self.calls.append(NoticeLiveCall(path: path, timeout: timeout))
        if !self.queue.isEmpty {
            let next = self.queue.removeFirst()
            self.lock.unlock()
            return next
        }
        self.waiters.append(waiter)
        self.lock.unlock()
        return nil
    }

    func cancelWaiters() {
        self.lock.lock()
        let pending = self.waiters
        self.waiters.removeAll()
        self.lock.unlock()
        for waiter in pending {
            waiter.resume(throwing: CancellationError())
        }
    }

    func snapshot() -> [NoticeLiveCall] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.calls
    }
}

private final class ScriptedPoster: NoticeLivePosting, @unchecked Sendable {
    private let lock = NSLock()
    private var failNext = false
    private var posts: [NoticeLivePost] = []
    private var removed: [Set<String>] = []
    private var items: [NoticeLiveOSItem] = []

    func failNextPost() {
        self.lock.lock()
        self.failNext = true
        self.lock.unlock()
    }

    func post(_ post: NoticeLivePost) async -> Bool {
        self.store(post)
    }

    func remove(_ identifiers: Set<String>) async {
        self.drop(identifiers)
    }

    func snapshot() async -> [NoticeLiveOSItem] {
        self.currentItems()
    }

    private func store(_ post: NoticeLivePost) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        if self.failNext {
            self.failNext = false
            return false
        }
        self.posts.append(post)
        self.items.append(NoticeLiveOSItem(
            identifier: post.identifier,
            verifiedNoticeID: nil,
            category: NoticeLivePresenter.noticeCategory,
            liveActivity: false
        ))
        return true
    }

    private func drop(_ identifiers: Set<String>) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.removed.append(identifiers)
        self.items.removeAll { identifiers.contains($0.identifier) }
    }

    private func currentItems() -> [NoticeLiveOSItem] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.items
    }

    func seed(_ item: NoticeLiveOSItem) {
        self.lock.lock()
        self.items.append(item)
        self.lock.unlock()
    }

    func postsSnapshot() -> [NoticeLivePost] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.posts
    }

    func removedSnapshot() -> [Set<String>] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.removed
    }
}

private final class NoticeLiveMinter: @unchecked Sendable {
    private let lock = NSLock()
    private var issued = 0

    func next() -> String {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.issued += 1
        return "solstone.notice." + String(format: "%032x", self.issued)
    }
}

private final class ScriptedClock: NoticeLiveClock, @unchecked Sendable {
    private let lock = NSLock()
    private var sleeps: [Duration] = []

    func sleep(_ duration: Duration) async {
        self.record(duration)
    }

    private func record(_ duration: Duration) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.sleeps.append(duration)
    }

    func sleepsSnapshot() -> [Duration] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.sleeps
    }
}

private final class RecordingSource: NoticeLiveSourceFetching, @unchecked Sendable {
    struct Call: Equatable {
        var port: Int
        var path: String
        var timeout: Duration
    }

    private let lock = NSLock()
    private(set) var recorded: [Call] = []

    func sourceRequest(localPort: Int, path: String, timeout: Duration) async throws -> (Data, Int) {
        self.record(localPort: localPort, path: path, timeout: timeout)
        return (Data("{}".utf8), 200)
    }

    private func record(localPort: Int, path: String, timeout: Duration) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.recorded.append(Call(port: localPort, path: path, timeout: timeout))
    }
}

private final class KeychainSeamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    private var deletes = 0
    private var nextUpdateStatus: OSStatus?

    var seam: PushKeyStore.SecItemSeam {
        PushKeyStore.SecItemSeam(
            copy: { _ in
                self.lock.lock()
                defer { self.lock.unlock() }
                if let stored = self.stored { return (errSecSuccess, stored) }
                return (errSecItemNotFound, nil)
            },
            add: { query in
                self.lock.lock()
                defer { self.lock.unlock() }
                if self.stored != nil { return errSecDuplicateItem }
                self.stored = query[kSecValueData as String] as? Data
                return errSecSuccess
            },
            delete: { _ in
                self.lock.lock()
                defer { self.lock.unlock() }
                self.deletes += 1
                self.stored = nil
                return errSecSuccess
            },
            update: { _, attributes in
                self.lock.lock()
                defer { self.lock.unlock() }
                if let forced = self.nextUpdateStatus {
                    self.nextUpdateStatus = nil
                    return forced
                }
                guard self.stored != nil else { return errSecItemNotFound }
                self.stored = attributes[kSecValueData as String] as? Data
                return errSecSuccess
            }
        )
    }

    func setNextUpdateStatus(_ status: OSStatus?) {
        self.lock.lock()
        self.nextUpdateStatus = status
        self.lock.unlock()
    }

    func setRawStored(_ data: Data?) {
        self.lock.lock()
        self.stored = data
        self.lock.unlock()
    }

    func deleteCount() -> Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.deletes
    }
}

private final class BlockingSourceClient: NoticeLiveSourceFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var didStart = false
    private var didCancel = false

    func sourceRequest(localPort: Int, path: String, timeout: Duration) async throws -> (Data, Int) {
        self.lock.withLock { self.didStart = true }
        do {
            try await Task.sleep(for: .seconds(30))
            return (Data("{}".utf8), 200)
        } catch {
            self.lock.withLock { self.didCancel = true }
            throw error
        }
    }

    func started() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.didStart
    }

    func wasCancelled() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.didCancel
    }
}

private struct StubProbeClient: NoticeProbeFetching {
    let handler: @Sendable (String) -> (Data?, Int, Bool)

    func cappedSourceRequest(
        localPort: Int,
        path: String,
        timeout: Duration,
        maxBytes: Int
    ) async throws -> (data: Data?, status: Int, truncated: Bool) {
        self.handler(path)
    }
}
