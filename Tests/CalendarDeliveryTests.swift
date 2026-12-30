// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import BackgroundTasks
import Foundation
import os
import XCTest

/// Calendar notes through the real transfer engine and spool: the hold until the paired journal
/// lists `calendar_notes`, the journal's answers, the waiting counts, and finish-syncing.
nonisolated final class CalendarDeliveryTests: XCTestCase {
    override func setUp() {
        super.setUp()
        CalendarIngestURLProtocol.reset()
    }

    override func tearDown() {
        CalendarIngestURLProtocol.reset()
        super.tearDown()
    }

    // MARK: waiting

    @MainActor
    func testWithNoJournalConnectedNotesWaitAndTheWaitingCountIncludesThem() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 3)
        await rig.harness.setUpAndConfirm()
        try await rig.waitFor("files queued") { rig.holder.pendingCount == 3 }

        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 0)
        XCTAssertEqual(captureUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, calendar: rig.holder).pending, 3)
        XCTAssertEqual(uploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, 3)
        await rig.holder.refreshNoteCounts()
        XCTAssertEqual(rig.holder.notesWaiting, 3)
        XCTAssertEqual(rig.harness.engine.state.notesWaiting, 3)
        let aggregate = await OnThisPhoneSnapshotAggregator.snapshot(share: rig.share, mobileSegmentUploader: rig.uploader, transferEngine: rig.engine)
        XCTAssertEqual(aggregate.items.filter { $0.sourceKind == .calendar }.count, 3)
        XCTAssertTrue(aggregate.items.filter { $0.sourceKind == .calendar }.allSatisfy { $0.sendState == .savedOnThisPhone })
        XCTAssertEqual(StatusPaneWaitingPresentation.build(
            mobileAggregateCount: 0, audioCount: 0, locationCount: 0, screencastCount: 0, watchCount: 0,
            calendarCount: rig.holder.pendingCount + rig.holder.failedCount
        ).total, 3)
    }

    @MainActor
    func testAnImportWithNoJournalConnectedNeverHasMoreThanTheWindowInTheSpool() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 8)
        await rig.harness.setUpAndConfirm()
        for _ in 0..<3 {
            rig.harness.engine.foreground()
            await rig.harness.engine.waitUntilIdle()
        }
        let queued = await rig.engine.itemSnapshots(sourceKey: "calendar").count
        XCTAssertEqual(queued, CalendarSourceEngine.Settings().importWindow)
        XCTAssertEqual(rig.harness.engine.setupStep, .importing)

        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
        await rig.engine.endpointAvailabilityChanged()
        try await rig.waitFor("the import arrives") {
            rig.harness.engine.setupStep == .on && rig.holder.pendingCount == 0 && rig.holder.deliveredCount == 8
        }
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 8)
        XCTAssertEqual(Set(CalendarIngestURLProtocol.calendarRequests.compactMap(\.fileName)).count, 8)
    }

    /// Through the real queue: off with no journal in reach, a restart, then a journal.
    @MainActor
    func testACalendarSwitchedOffOfflineStaysCancelledThroughARestartAndGoesOnceItIsOnAgain() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 8)
        rig.harness.provider.addCalendar("cal-home", title: "Home")
        // In the same file as the first meeting.
        rig.harness.provider.events.append(CalendarSourceEngineTests.meeting(
            "HOME-1", calendar: "cal-home", title: "dinner", CalendarFixtures.at(2026, 10, 22, 19, 0), lastModified: "2026-10-10T10:00:00-06:00"
        ))
        await rig.harness.setUpAndConfirm()
        await rig.harness.engine.setCalendar("cal-work", followed: false)
        await rig.harness.relaunch()
        await rig.harness.check()

        func waiting(_ engine: TransferEngine) async -> [Int] {
            await engine.itemSnapshots(sourceKey: "calendar").map { CalendarTransfer.noteCount($0.manifest) }
        }
        let left = await waiting(rig.engine)
        XCTAssertEqual(left, [1])
        let restarted = TransferEngine(
            spool: TransferSpool(rootURL: rig.root.appendingPathComponent("Transfers", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: .ephemeral),
            endpointResolver: rig.resolver
        )
        try await restarted.initialize()
        let afterRestart = await waiting(restarted)
        XCTAssertEqual(afterRestart, [1])

        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
        await rig.engine.endpointAvailabilityChanged()
        try await rig.waitFor("the other calendar's note arrives") { rig.holder.deliveredCount == 1 && rig.holder.pendingCount == 0 }
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 1)

        // The same notes give the same files as the ones that were cancelled.
        await rig.harness.engine.setCalendar("cal-work", followed: true)
        XCTAssertEqual(rig.harness.engine.calendars.first { $0.id == "cal-work" }?.importStep, .readyToConfirm(count: 8))
        await rig.harness.engine.confirmCalendar("cal-work")
        try await rig.waitFor("the calendar switched on again arrives") { rig.holder.deliveredCount == 9 && rig.holder.pendingCount == 0 }
        XCTAssertEqual(Set(CalendarIngestURLProtocol.calendarRequests.compactMap(\.fileName)).count, 9)
    }

    /// The journal is in reach the whole time. Nothing of the calendar goes before the switch-off is finished.
    @MainActor
    func testNothingGoesWhileASwitchOffIsUnfinished() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 2)
        rig.harness.provider.addCalendar("cal-home", title: "Home")
        rig.harness.provider.events.append(CalendarSourceEngineTests.meeting(
            "HOME-1", calendar: "cal-home", title: "dinner", CalendarFixtures.at(2026, 10, 22, 19, 0), lastModified: "2026-10-10T10:00:00-06:00"
        ))
        await rig.harness.setUpAndConfirm()
        rig.harness.stopAt(.afterStepWritten)
        await rig.harness.engine.setCalendar("cal-work", followed: false)
        await rig.harness.engine.waitUntilIdle()
        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
        await rig.engine.endpointAvailabilityChanged()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 0)
        XCTAssertGreaterThan(rig.holder.pendingCount, 0)
        XCTAssertEqual(sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, 0, "a sync does not wait on them")

        await rig.harness.relaunch()
        try await rig.waitFor("the other calendar's note arrives") { rig.holder.deliveredCount == 1 && rig.holder.pendingCount == 0 }
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 1)
    }

    /// The queue holds a file it could send, and the switch-off can't look into it. It reads again just before the
    /// journal is back, or with the journal in reach the whole time, and the source hasn't looked since.
    @MainActor
    func testAFileASwitchOffCouldNotReadDoesNotGoWhenTheJournalIsBack() async throws {
        for (relaunches, inReach) in [(false, false), (true, false), (false, true)] {
            let label = "relaunches=\(relaunches) inReach=\(inReach)"
            CalendarIngestURLProtocol.reset()
            let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
            let primed = try await rig.prime()
            XCTAssertTrue(primed, label)
            rig.resolver.set(.unavailable("waiting"))
            rig.addMeetings(count: 2)
            rig.harness.provider.addCalendar("cal-home", title: "Home")
            // In the same file as the first meeting.
            rig.harness.provider.events.append(CalendarSourceEngineTests.meeting(
                "HOME-1", calendar: "cal-home", title: "dinner", CalendarFixtures.at(2026, 10, 22, 19, 0), lastModified: "2026-10-10T10:00:00-06:00"
            ))
            await rig.harness.setUpAndConfirm()
            func waiting() async -> [Int] {
                await rig.engine.itemSnapshots(sourceKey: "calendar").map { CalendarTransfer.noteCount($0.manifest) }.sorted()
            }
            var counts = await waiting()
            XCTAssertEqual(counts, [1, 2], label)
            let queued = await rig.engine.itemSnapshots(sourceKey: "calendar")
            let shared = try XCTUnwrap(queued.first { CalendarTransfer.noteCount($0.manifest) == 2 })
            let part = try XCTUnwrap(shared.manifest.payloadParts.first)
            let payload = rig.root.appendingPathComponent("Transfers/queued/\(shared.itemID.uuidString)/\(part.relativePath)")

            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: payload.path)
            if inReach { rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a"))) }
            await rig.harness.engine.setCalendar("cal-work", followed: false)
            await rig.harness.engine.waitUntilIdle()
            if relaunches {
                // A new process holds nothing.
                rig.holder.sendingHeld(.off)
                await rig.gate.hold(false)
                rig.harness.rebuild()
                await rig.harness.engine.launch()
                XCTAssertTrue(rig.holder.heldForSwitchOff, "from the launch on, \(label)")
                await rig.harness.engine.waitUntilIdle()
            }
            XCTAssertTrue(rig.holder.heldForSwitchOff, label)
            counts = await waiting()
            XCTAssertEqual(counts, [2], "what can be read is cancelled, \(label)")
            XCTAssertEqual(rig.releases.whileOwed, 0, "not let go for a moment either, \(label)")
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: payload.path)

            rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
            await rig.engine.endpointAvailabilityChanged()
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 0, label)
            let left = await rig.engine.itemSnapshots(sourceKey: "calendar")
            XCTAssertEqual(left.map(\.itemID), [shared.itemID], label)
            XCTAssertFalse(left.contains { $0.state == .attention }, "not tried either, \(label)")
            XCTAssertEqual(sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, 0, "a sync does not wait on it, \(label)")

            await rig.harness.check()
            try await rig.waitFor("the other calendar's note arrives, \(label)") { rig.holder.deliveredCount == 1 && rig.holder.pendingCount == 0 }
            XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 1, label)
            XCTAssertNotEqual(CalendarIngestURLProtocol.calendarRequests.first?.fileName, part.filename, "not the file with both, \(label)")
        }
    }

    /// A sync that looks at that moment would end with files still waiting.
    @MainActor
    func testTheMomentOfLookingIsNotTakenForNothingToSend() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 1)
        await rig.harness.setUpAndConfirm()
        try await rig.waitFor("queued") { rig.holder.pendingCount == 1 }
        let expected: [(CalendarSendingHold, Int)] = [(.whileLooking, 1), (.on, 0), (.whileLooking, 0), (.off, 1)]
        for (hold, sendable) in expected {
            rig.holder.sendingHeld(hold)
            XCTAssertEqual(sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, sendable, "\(hold)")
        }
    }

    /// The phone's zone goes by another name, with the same clock. The same events make the same files, and the queue
    /// has them already.
    @MainActor
    func testTheSameEventsUnderAnotherNameOfTheZoneAreQueuedOnce() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 2)
        await rig.harness.setUpAndConfirm()
        rig.harness.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Boise"))
        rig.harness.engine.restartFirstSetup()
        await rig.harness.setUpAndConfirm()
        XCTAssertNil(try rig.harness.store.pendingStep)
        XCTAssertEqual(rig.harness.engine.setupStep, .on)
        let queued = await rig.engine.itemSnapshots(sourceKey: "calendar").count
        XCTAssertEqual(queued, 2)

        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
        await rig.engine.endpointAvailabilityChanged()
        try await rig.waitFor("the queued files were sent") { rig.holder.deliveredCount == 2 && rig.holder.pendingCount == 0 }
    }

    /// The other calendar's event waits alone in one file and with the cancelled one in another. Taking the cancelled
    /// one out leaves the same file twice, under two names of the zone.
    @MainActor
    func testASwitchOffThatLeavesAFileTheQueueHasFinishes() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.harness.provider.addCalendar("cal-home", title: "Home")
        rig.addMeetings(count: 1)
        rig.harness.provider.events.append(CalendarSourceEngineTests.meeting(
            "HOME-1", calendar: "cal-home", title: "dinner", CalendarFixtures.at(2026, 10, 22, 19, 0), lastModified: "2026-10-10T10:00:00-06:00"
        ))
        await rig.harness.setUpAndConfirm(calendarIDs: ["cal-home"])
        func waiting() async -> [Int] {
            await rig.engine.itemSnapshots(sourceKey: "calendar").map { CalendarTransfer.noteCount($0.manifest) }.sorted()
        }
        var counts = await waiting()
        XCTAssertEqual(counts, [1])
        rig.harness.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Boise"))
        rig.harness.engine.restartFirstSetup()
        await rig.harness.setUpAndConfirm()
        counts = await waiting()
        XCTAssertEqual(counts, [1, 2])

        await rig.harness.engine.setCalendar("cal-work", followed: false)
        await rig.harness.engine.waitUntilIdle()
        XCTAssertNil(try rig.harness.store.pendingStep)
        counts = await waiting()
        XCTAssertEqual(counts, [1])
        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
        await rig.engine.endpointAvailabilityChanged()
        try await rig.waitFor("the other calendar's note arrives") { rig.holder.deliveredCount == 1 && rig.holder.pendingCount == 0 }
    }

    @MainActor
    func testSwitchingACalendarOffTakesBackWhatTheJournalTurnedAway() async throws {
        CalendarIngestURLProtocol.answer = "calendar_note_invalid"
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.addMeetings(count: 1)
        await rig.harness.setUpAndConfirm()
        try await rig.waitFor("refused") { rig.holder.failedCount == 1 }
        await rig.harness.engine.setCalendar("cal-work", followed: false)
        let left = await rig.engine.itemSnapshots(sourceKey: "calendar").count
        XCTAssertEqual(left, 0)
    }

    /// iOS can start the app before the device is first unlocked, and then none of the queue can be read.
    @MainActor
    func testAQueueNotFullyReadIsNeverTakenForAllThereIs() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 2)
        await rig.harness.setUpAndConfirm()
        let transfers = rig.root.appendingPathComponent("Transfers", isDirectory: true)
        let queued = try FileManager.default.contentsOfDirectory(at: transfers.appendingPathComponent("queued", isDirectory: true), includingPropertiesForKeys: nil)
        XCTAssertEqual(queued.count, 2)
        func setReadable(_ readable: Bool, _ urls: [URL]) throws {
            for url in urls {
                try FileManager.default.setAttributes([.posixPermissions: readable ? 0o600 : 0], ofItemAtPath: url.path)
            }
        }
        func launched() async throws -> (engine: TransferEngine, delivery: CalendarTransferDelivery) {
            let engine = TransferEngine(
                spool: TransferSpool(rootURL: transfers),
                transport: TransferTransport(sessionConfiguration: .ephemeral),
                endpointResolver: rig.resolver
            )
            try await engine.initialize()
            return (engine, CalendarTransferDelivery(engine: engine, stagingURL: rig.root.appendingPathComponent("staging", isDirectory: true)))
        }
        let manifests = queued.map { $0.appendingPathComponent(TransferSpool.manifestFilename) }

        try setReadable(false, manifests)
        let locked = try await launched()
        try setReadable(true, manifests)
        let none = await locked.delivery.waitingFiles()
        XCTAssertTrue(none.files.isEmpty)
        XCTAssertFalse(none.complete)
        XCTAssertFalse(none.unread, "nothing of it can go in this launch")

        let unlocked = try await launched()
        let all = await unlocked.delivery.waitingFiles()
        XCTAssertEqual(all.files.count, 2)
        XCTAssertTrue(all.complete)
        XCTAssertFalse(all.unread)

        let snapshot = await unlocked.engine.itemSnapshots(sourceKey: "calendar")[0]
        let part = try XCTUnwrap(snapshot.manifest.payloadParts.first)
        let payload = transfers.appendingPathComponent("queued/\(snapshot.itemID.uuidString)/\(part.relativePath)")
        try setReadable(false, [payload])
        let some = await unlocked.delivery.waitingFiles()
        XCTAssertEqual(some.files.count, 1)
        XCTAssertFalse(some.complete)
        XCTAssertTrue(some.unread)
        try setReadable(true, [payload])
    }

    @MainActor
    func testNotesWaitWhileThePairedJournalDoesNotListCalendarNotesAndGoOnceItDoes() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["something_else"])
        rig.addMeetings(count: 2)
        await rig.harness.setUpAndConfirm()
        try await rig.waitFor("journal read") { rig.holder.capability == .notListed }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 0)
        XCTAssertTrue(rig.holder.waitingForJournalUpdate)
        XCTAssertTrue(rig.harness.engine.state.waitingForJournalUpdate)
        let snapshot = await rig.engine.snapshot()
        XCTAssertFalse(snapshot.endpointHeld, "the engine as a whole is never held for calendar notes")

        rig.report.set(.read(version: "2.2.0", capabilities: ["calendar_notes"]))
        await rig.gate.journalChanged(identity: "journal-a", version: "2.2.0")
        try await rig.waitFor("calendar files delivered") { rig.holder.deliveredCount == 2 && rig.holder.pendingCount == 0 }
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 2)
        XCTAssertFalse(rig.holder.waitingForJournalUpdate)

        let envelope = try XCTUnwrap(CalendarIngestURLProtocol.calendarRequests.first?.envelope)
        XCTAssertEqual(envelope["source"] as? String, "calendar")
        let file = try XCTUnwrap((envelope["files"] as? [[String: Any]])?.first?["submitted"] as? String)
        XCTAssertTrue(file.range(of: #"^calendar_[0-9a-f]{64}\.jsonl$"#, options: .regularExpression) != nil)
        XCTAssertTrue(((envelope["segment"] as? String) ?? "").hasSuffix("_300"))
        XCTAssertEqual(Set(CalendarIngestURLProtocol.calendarRequests.compactMap(\.fileName)).count, 2)
    }

    @MainActor
    func testNotesQueuedForAJournalThatListsTheCapabilityNeverGoToARePairedJournalThatDoesNot() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        let primed = try await rig.prime()
        XCTAssertTrue(primed)
        await rig.engine.pause()
        rig.addMeetings(count: 2)
        await rig.harness.setUpAndConfirm()
        try await rig.waitFor("files queued") { rig.holder.pendingCount == 2 }

        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-b")))
        rig.report.set(.read(version: "2.0.9", capabilities: []))
        await rig.engine.resume()
        await rig.engine.kick()
        try await rig.waitFor("the new journal was read") { rig.holder.capability == .notListed }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 0)
        XCTAssertTrue(rig.harness.engine.state.waitingForJournalUpdate)
        XCTAssertEqual(rig.holder.pendingCount, 2)
    }

    @MainActor
    func testAFileChosenForOneJournalIsNotSentWhenThePairingChangesBeforeItGoes() async throws {
        let box = CalendarRigBox()
        let rig = try await CalendarDeliveryRig(
            report: .read(version: "2.2.0", capabilities: ["calendar_notes"]),
            bodyBuilder: { item, spool in
                // The pairing changes while the chosen file's body is being built.
                if item.manifest.source == "calendar" {
                    box.repair()
                }
                return try DefaultTransferBodyBuilder.build(item: item, spool: spool)
            }
        )
        box.resolver = rig.resolver
        box.report = rig.report
        rig.addMeetings(count: 1)
        await rig.harness.setUpAndConfirm()
        try await rig.waitFor("the new journal was read") { box.repaired && rig.holder.capability == .notListed }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 0)
        XCTAssertEqual(rig.holder.pendingCount, 1)
        let snapshot = await rig.engine.itemSnapshots(sourceKey: "calendar")
        XCTAssertEqual(snapshot.first?.attempts, 0, "turning a file away is not an attempt")
    }

    @MainActor
    func testTheGateIsAskedAtTheMomentOfSendingForTheEndpointItIsSentTo() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        let manifest = CalendarDeliveryRig.manifest(sourceKey: "calendar")
        let listed = CalendarDeliveryRig.endpoint(credential: "journal-a")
        let other = CalendarDeliveryRig.endpoint(credential: "journal-b")
        let beforeRead = await rig.gate.admits(manifest: manifest, endpoint: listed)
        XCTAssertFalse(beforeRead)
        try await rig.waitFor("listed") { rig.holder.capability == .listed }
        let afterRead = await rig.gate.admits(manifest: manifest, endpoint: listed)
        XCTAssertTrue(afterRead)

        rig.report.set(.read(version: "2.0.9", capabilities: []))
        rig.resolver.set(.available(other))
        let repaired = await rig.gate.admits(manifest: manifest, endpoint: other)
        XCTAssertFalse(repaired, "a different pairing starts again from not known")
        try await rig.waitFor("older journal") { rig.holder.capability == .notListed }
        let repairedAfterRead = await rig.gate.admits(manifest: manifest, endpoint: other)
        XCTAssertFalse(repairedAfterRead)
        XCTAssertEqual(rig.report.reads, 2)

        var reconnected = other
        reconnected.port = 7072
        reconnected.baseURL = URL(string: "http://127.0.0.1:7072")!
        rig.resolver.set(.available(reconnected))
        rig.report.set(.read(version: "2.2.0", capabilities: ["calendar_notes"]))
        let reconnect = await rig.gate.admits(manifest: manifest, endpoint: reconnected)
        XCTAssertFalse(reconnect)
        try await rig.waitFor("same journal on a new port") { rig.holder.capability == .listed }
        XCTAssertEqual(rig.report.reads, 3)
        rig.resolver.set(.available(listed))
        let backAgain = await rig.gate.admits(manifest: manifest, endpoint: listed)
        XCTAssertFalse(backAgain, "what an earlier connection said is not trusted")
        try await rig.waitFor("original endpoint read again") { rig.report.reads == 4 }
    }

    func testAFailedReadIsTriedAgainLaterAndNeverCountsAsNotListed() async {
        let delay = Duration.milliseconds(300)
        for failed in [true, false] {
            let report = CalendarReportBox(failed ? .failed : .read(version: "2", capabilities: []))
            let gate = CalendarTransfer.makeGate(
                read: { _ in report.read() },
                isCurrent: { _ in failed || report.reads > 1 },
                retryDelay: delay
            )
            let retry = expectation(description: "retry wakes the queue")
            let listed = expectation(description: "listed wakes the queue")
            let start = ContinuousClock.now
            await gate.connect(wake: {
                if report.reads == 1 {
                    XCTAssertGreaterThanOrEqual(start.duration(to: .now), delay)
                    retry.fulfill()
                } else {
                    listed.fulfill()
                }
            }, publish: { capability in XCTAssertEqual(capability, .listed) })
            let manifest = CalendarDeliveryRig.manifest(sourceKey: "calendar")
            let endpoint = CalendarDeliveryRig.endpoint(credential: "journal-a")
            for _ in 0..<5 {
                let early = await gate.admits(manifest: manifest, endpoint: endpoint)
                XCTAssertFalse(early)
            }
            await fulfillment(of: [retry], timeout: 3)
            XCTAssertEqual(report.reads, 1)
            report.set(.read(version: "2.2.0", capabilities: ["calendar_notes"]))
            let retrying = await gate.admits(manifest: manifest, endpoint: endpoint)
            XCTAssertFalse(retrying)
            await fulfillment(of: [listed], timeout: 3)
            let admitted = await gate.admits(manifest: manifest, endpoint: endpoint)
            XCTAssertTrue(admitted)
            XCTAssertEqual(report.reads, 2)
        }
    }

    func testSwitchOffHoldsOnlyCalendarThroughAReadReconnectAndJournalChange() async {
        let started = expectation(description: "one pending read")
        let (blocked, release) = AsyncStream<Void>.makeStream()
        let report = CalendarReportBox(.read(version: "2", capabilities: ["calendar_notes"]))
        let gate = CalendarTransfer.makeGate(read: { _ in
            let response = report.read()
            if report.reads == 1 {
                started.fulfill()
                for await _ in blocked {}
            }
            return response
        })
        let first = expectation(description: "the pending listing wakes")
        let second = expectation(description: "the new listing wakes")
        let wakes = OSAllocatedUnfairLock(initialState: 0)
        let publications = OSAllocatedUnfairLock<[SourceCapabilityGate.Capability]>(initialState: [])
        await gate.connect(wake: {
            let count = wakes.withLock { $0 += 1; return $0 }
            if count == 1 { first.fulfill() }
            if count == 4 { second.fulfill() }
        }, publish: { result in publications.withLock { $0.append(result) } })
        let calendar = CalendarDeliveryRig.manifest(sourceKey: "calendar")
        let original = CalendarDeliveryRig.endpoint(credential: "journal-a")
        let next = CalendarDeliveryRig.endpoint(credential: "journal-b")
        _ = await gate.admits(manifest: calendar, endpoint: original)
        await fulfillment(of: [started], timeout: 3)
        _ = await gate.admits(manifest: calendar, endpoint: original)
        await gate.hold(true)
        release.finish()
        await fulfillment(of: [first], timeout: 3)
        let held = await gate.admits(manifest: calendar, endpoint: original)
        XCTAssertFalse(held)
        let other = await gate.admits(manifest: CalendarDeliveryRig.manifest(sourceKey: "watch-audio"), endpoint: next)
        XCTAssertTrue(other)
        let reconnect = await gate.admits(manifest: calendar, endpoint: next)
        XCTAssertFalse(reconnect)
        XCTAssertEqual(publications.withLock { $0 }, [.listed], "a hold precedes endpoint reset")
        await gate.journalChanged(identity: "journal-b", version: "2")
        await gate.journalChanged(identity: "journal-b", version: "2")
        let changed = await gate.admits(manifest: calendar, endpoint: next)
        XCTAssertFalse(changed)
        XCTAssertEqual(report.reads, 1)
        XCTAssertEqual(wakes.withLock { $0 }, 2)
        await gate.hold(false)
        await gate.hold(false)
        XCTAssertEqual(wakes.withLock { $0 }, 3)
        let waiting = await gate.admits(manifest: calendar, endpoint: next)
        XCTAssertFalse(waiting)
        await fulfillment(of: [second], timeout: 3)
        let admitted = await gate.admits(manifest: calendar, endpoint: next)
        XCTAssertTrue(admitted)
        XCTAssertEqual(publications.withLock { $0 }, [.listed, .unknown, .listed])
        XCTAssertEqual(report.reads, 2)
    }

    func testLateListingCannotOverrideOmissionAtTheSameEndpoint() async {
        for duringRead in [true, false] {
            let started = expectation(description: "old reply suspended")
            let returned = expectation(description: "old reply released")
            let omitted = expectation(description: "fresh omission")
            let stale = expectation(description: "stale publication or wake")
            stale.isInverted = true
            let (blocked, release) = AsyncStream<Void>.makeStream()
            let pause: @Sendable () async -> Void = {
                started.fulfill()
                for await _ in blocked {}
                returned.fulfill()
            }
            let report = CalendarReportBox(.read(version: "2", capabilities: ["calendar_notes"]))
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let gate = CalendarTransfer.makeGate(read: { _ in
                let response = report.read()
                if duringRead && report.reads == 1 { await pause() }
                return response
            }, isCurrent: { _ in
                checks.withLock { $0 += 1 }
                if !duringRead && report.reads == 1 { await pause() }
                return true
            })
            let endpoint = CalendarDeliveryRig.endpoint(credential: "journal-a")
            let calendar = CalendarDeliveryRig.manifest(sourceKey: "calendar")
            await gate.journalChanged(identity: "a", version: "2")
            _ = await gate.admits(manifest: calendar, endpoint: endpoint)
            await fulfillment(of: [started], timeout: 3)
            report.set(.read(version: "2", capabilities: nil))
            await gate.journalChanged(identity: duringRead ? "b" : "a", version: duringRead ? "2" : "3")
            await gate.connect(wake: { stale.fulfill() }, publish: { result in
                if result == .notListed { omitted.fulfill() } else { stale.fulfill() }
            })
            _ = await gate.admits(manifest: calendar, endpoint: endpoint)
            await fulfillment(of: [omitted], timeout: 3)
            release.finish()
            await fulfillment(of: [returned], timeout: 3)
            await fulfillment(of: [stale], timeout: 0.2)
            XCTAssertEqual(checks.withLock { $0 }, duringRead ? 1 : 2)
            let admitted = await gate.admits(manifest: calendar, endpoint: endpoint)
            XCTAssertFalse(admitted)
            XCTAssertEqual(report.reads, 2)
        }
    }

    @MainActor
    func testAMissingAMalformedOrAFailedCapabilitiesReadHoldsNotesAndTheVersionIsStillRead() async throws {
        let bodies: [(String, Int, String?, JournalStatusReport)] = [
            (#"{"version":{"current":"2.1.0"}}"#, 200, "2.1.0", .read(version: "2.1.0", capabilities: nil)),
            (#"{"version":{"current":"2.1.1"},"capabilities":"calendar_notes"}"#, 200, "2.1.1", .read(version: "2.1.1", capabilities: nil)),
            (#"{"version":{"current":"2.1.2"},"capabilities":[1,"calendar_notes"]}"#, 200, "2.1.2", .read(version: "2.1.2", capabilities: nil)),
            (#"{"version":{"current":"2.1.3"},"capabilities":["calendar_notes"]}"#, 200, "2.1.3", .read(version: "2.1.3", capabilities: ["calendar_notes"])),
            (#"{"error":"down"}"#, 503, nil, .failed),
        ]
        for (body, status, version, expected) in bodies {
            CalendarIngestURLProtocol.statusBody = (status, Data(body.utf8))
            let client = AuthenticatedHomeClient(sessionFactory: { _ in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [CalendarIngestURLProtocol.self]
                return URLSession(configuration: configuration)
            })
            let fetchedVersion = await client.fetchStatus(localPort: 7071)
            let report = await client.fetchStatusReport(localPort: 7071)
            XCTAssertEqual(fetchedVersion, version, body)
            XCTAssertEqual(report, expected, body)
            XCTAssertEqual(report.lists("calendar_notes"), expected == .read(version: "2.1.3", capabilities: ["calendar_notes"]), body)
        }

        for report in [JournalStatusReport.read(version: "2.1.0", capabilities: nil), .failed] {
            let rig = try await CalendarDeliveryRig(report: report)
            rig.addMeetings(count: 1)
            await rig.harness.setUpAndConfirm()
            try await rig.waitFor("queued") { rig.holder.pendingCount == 1 }
            try await rig.waitFor("read") { rig.report.reads >= 1 }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 0)
            CalendarIngestURLProtocol.reset()
        }
    }

    @MainActor
    func testOnlyASuccessfulReadLackingCalendarNotesReportsWaitingForAJournalUpdate() async throws {
        let rig = try await CalendarDeliveryRig(report: .failed)
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 1)
        await rig.harness.setUpAndConfirm()
        try await rig.waitFor("queued") { rig.holder.pendingCount == 1 }
        XCTAssertFalse(rig.harness.engine.state.waitingForJournalUpdate, "no read yet this connection")
        XCTAssertEqual(rig.holder.heldForJournalCount, 0, "before a read the notes are ordinary waiting")

        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
        await rig.engine.kick()
        try await rig.waitFor("failed read") { rig.report.reads >= 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(rig.holder.capability, .unknown)
        XCTAssertFalse(rig.harness.engine.state.waitingForJournalUpdate, "a failed read is not a journal without calendar notes")

        XCTAssertEqual(rig.holder.heldForJournalCount, 0)
        rig.report.set(.read(version: "2.0.9", capabilities: ["other"]))
        try await rig.waitFor("read retried") { rig.holder.capability == .notListed }
        XCTAssertTrue(rig.harness.engine.state.waitingForJournalUpdate)
        XCTAssertEqual(rig.holder.heldForJournalCount, 1)
        XCTAssertEqual(sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, 0)
    }

    // MARK: the journal's answers

    @MainActor
    func testEveryAnswerFromTheJournalIsHandledAsTheContractSays() async throws {
        for answer in ["ok", "duplicate", "collision", "segment_removed", "calendar_note_invalid"] {
            CalendarIngestURLProtocol.reset()
            CalendarIngestURLProtocol.answer = answer
            let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
            rig.addMeetings(count: 1)
            await rig.harness.setUpAndConfirm()
            if answer == "calendar_note_invalid" {
                try await rig.waitFor("refused") { rig.holder.failedCount == 1 }
                XCTAssertEqual(rig.holder.pendingCount, 0, answer)
                let snapshot = await rig.engine.itemSnapshots(sourceKey: "calendar")
                XCTAssertEqual(snapshot.first?.manifest.attention?.journalReasonCode, "calendar_note_invalid")
            } else {
                try await rig.waitFor("settled \(answer)") { rig.holder.pendingCount == 0 && rig.holder.deliveredCount == 1 }
                XCTAssertEqual(rig.holder.failedCount, 0, answer)
            }
            let requests = CalendarIngestURLProtocol.calendarRequests.count
            await rig.engine.kick()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, requests, "\(answer) is not sent again")
        }
    }

    @MainActor
    func testAnImportCarriesOnWhenTheJournalTurnsItsFilesAway() async throws {
        CalendarIngestURLProtocol.answer = "calendar_note_invalid"
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 7)
        await rig.harness.setUpAndConfirm()
        let queued = await rig.engine.itemSnapshots(sourceKey: "calendar").count
        XCTAssertEqual(queued, 3, "the window is full before the journal answers")
        // Only the refusals free the window now: nothing else asks the import for more.
        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
        await rig.engine.endpointAvailabilityChanged()
        try await rig.waitFor("every file was offered and turned away") {
            rig.harness.engine.setupStep == .on && rig.holder.failedCount == 7
        }
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 7)
        XCTAssertEqual(rig.holder.pendingCount, 0)
    }

    @MainActor
    func testLaunchClearsWhatAKillLeftInTheStagingFolder() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        let staging = rig.root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let leftover = staging.appendingPathComponent("\(UUID().uuidString)-calendar_half.jsonl")
        try Data("{\"partial\"".utf8).write(to: leftover)
        await rig.harness.engine.launch()
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
    }

    // MARK: drains

    @MainActor
    func testFinishSyncingWaitsForAnotherSourcesRetryLeavesTheEngineUnheldAndEndsPausedWithCalendarNotesLeft() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: [])
        rig.addMeetings(count: 2)
        await rig.harness.setUpAndConfirm()
        try await rig.waitFor("held for the journal") { rig.holder.capability == .notListed && rig.holder.pendingCount == 2 }

        CalendarIngestURLProtocol.failFirstWatchAttempts = 1
        let watchManifest = ObserverAudioTransferEnqueuer.makeManifest(
            itemID: UUID(),
            source: ObserverAudioTransferSource.watch,
            platform: "watchos",
            createdAt: Date(timeIntervalSinceNow: -3_600),
            segment: "120000_300",
            day: "20261020",
            startedAt: Date(timeIntervalSinceNow: -3_600),
            durationS: 300,
            sources: ["audio"],
            chunkIndex: 0,
            sessionID: UUID(),
            modeRawValue: "meeting",
            segmentID: UUID(),
            payloadParts: [ObserverAudioTransferEnqueuer.audioPart()]
        )
        try await rig.engine.enqueue(manifest: watchManifest, payloads: ["audio": Data(repeating: 7, count: 512)])
        try await rig.waitFor("first watch attempt failed") { CalendarIngestURLProtocol.watchRequests >= 1 }
        try await rig.waitFor("the retry is counted") { rig.watch.pendingCount == 1 && rig.mirror.backoffPendingCount == 1 }

        let handle = CalendarFinishSyncingHandle()
        var endpointEverHeld = false
        let coordinator = FinishSyncingCoordinator(
            totals: { sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder) },
            heldTotals: { uploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder) },
            inFlight: { uploadInFlight(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder) },
            backoff: {
                endpointEverHeld = endpointEverHeld || rig.mirror.endpointHeld
                return uploadBackoff(mirror: rig.mirror)
            },
            drive: { await rig.engine.kick() },
            setPacingMode: { await rig.engine.setPacingMode($0) },
            isConnected: { true },
            disconnect: {},
            scheduling: CalendarNoScheduling(),
            settleInterval: .milliseconds(250)
        )
        await coordinator.runTask(handle)

        XCTAssertEqual(rig.watch.pendingCount + rig.watch.failedCount, 0, "finish-syncing waited for the retry")
        XCTAssertGreaterThanOrEqual(CalendarIngestURLProtocol.watchRequests, 2)
        XCTAssertFalse(endpointEverHeld)
        XCTAssertEqual(coordinator.lastOutcome, .paused)
        XCTAssertEqual(handle.completedSuccess, false)
        XCTAssertEqual(CalendarIngestURLProtocol.calendarRequests.count, 0)
    }

    @MainActor
    func testFinishSyncingDoesNotWaitOnImportFilesHeldWhilePausedOrUnreadable() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.resolver.set(.unavailable("waiting"))
        rig.addMeetings(count: 7)
        await rig.harness.setUpAndConfirm()
        rig.harness.engine.pause()
        rig.resolver.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-a")))
        await rig.engine.endpointAvailabilityChanged()
        try await rig.waitFor("the queued files were sent") { rig.holder.deliveredCount == 3 && rig.holder.inFlightCount == 0 }
        XCTAssertEqual(rig.holder.pendingCount, 4, "the rest wait in the source's own store")
        XCTAssertEqual(uploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, 4)
        XCTAssertEqual(sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, 0)

        let settle = Duration.seconds(5)
        let handle = CalendarFinishSyncingHandle()
        let coordinator = FinishSyncingCoordinator(
            totals: { sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder) },
            heldTotals: { uploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder) },
            inFlight: { uploadInFlight(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder) },
            backoff: { uploadBackoff(mirror: rig.mirror) },
            drive: { await rig.engine.kick() },
            setPacingMode: { await rig.engine.setPacingMode($0) },
            isConnected: { true },
            disconnect: {},
            scheduling: CalendarNoScheduling(),
            settleInterval: settle
        )
        let started = ContinuousClock.now
        await coordinator.runTask(handle)
        XCTAssertLessThan(ContinuousClock.now - started, settle, "nothing it could send was left to wait on")
        XCTAssertEqual(coordinator.lastOutcome, .paused, "the owner's count keeps them")
        XCTAssertEqual(handle.completedSuccess, false)

        // The same while the calendar cannot be read.
        rig.harness.provider.accessValue = .denied
        await rig.harness.engine.resume()
        XCTAssertEqual(rig.harness.engine.importFilesHeld, 4)
        XCTAssertEqual(sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, 0)
        rig.harness.provider.accessValue = .full
        XCTAssertEqual(rig.harness.engine.importFilesHeld, 0)
        XCTAssertEqual(sendableUploadTotals(mobileSegment: rig.mobile, watch: rig.watch, share: rig.share, calendar: rig.holder).pending, 4)
    }

    @MainActor
    func testRefreshTimeIsAskedForOnlyWhenItsRegistrationSucceeded() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.addMeetings(count: 1)
        await rig.harness.setUpAndConfirm()
        XCTAssertTrue(rig.harness.engine.wantsBackgroundRefresh)

        var submitted = 0
        let neverRegistered = CalendarBackgroundRefresh(
            engine: rig.harness.engine, registrationStandIn: { true }, submitter: { _ in submitted += 1 }
        )
        await neverRegistered.scheduleAsync()
        XCTAssertEqual(submitted, 0, "a launch that never registered asks for nothing")

        let refused = CalendarBackgroundRefresh(
            engine: rig.harness.engine, registrationStandIn: { false }, submitter: { _ in submitted += 1 }
        )
        refused.register()
        await refused.scheduleAsync()
        XCTAssertEqual(submitted, 0, "a registration iOS refused asks for nothing")

        let registered = CalendarBackgroundRefresh(
            engine: rig.harness.engine, registrationStandIn: { true }, submitter: { _ in submitted += 1 }
        )
        registered.register()
        await registered.scheduleAsync()
        XCTAssertEqual(submitted, 1, "a registered refresh is asked for")
    }

    @MainActor
    func testPhotosBacklogRequestsProcessingWithNetworkAndStopsWhenCaughtUp() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        var requests: [BGTaskRequest] = []
        let refresh = CalendarBackgroundRefresh(engine: rig.harness.engine, registrationStandIn: { true },
                                                submitter: { requests.append($0) })
        var pending = true
        refresh.photos = PhotosRefreshOpportunity(wantsRefresh: { true }, hasBacklog: { pending },
                                                  connect: { true }, deliver: { true }, release: {})
        refresh.register()
        await refresh.scheduleAsync()
        XCTAssertEqual(requests.map(\.identifier), [CalendarBackgroundRefresh.photosProcessingIdentifier,
                                                    CalendarBackgroundRefresh.identifier])
        XCTAssertEqual((requests.first as? BGProcessingTaskRequest)?.requiresNetworkConnectivity, true)
        pending = false
        requests.removeAll()
        await refresh.scheduleAsync()
        XCTAssertEqual(requests.map(\.identifier), [CalendarBackgroundRefresh.identifier])
    }

    @MainActor
    func testAppRefreshSubmitsPhotosProcessingAfterDeferredScanAndHonorsCooldownDate() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        await rig.harness.engine.launch()
        var requests: [BGTaskRequest] = []
        let refresh = CalendarBackgroundRefresh(engine: rig.harness.engine, registrationStandIn: { true },
                                                submitter: { requests.append($0) })
        var deferred = false
        var allowLargeValues: [Bool] = []
        var earliestDate: Date?
        refresh.photos = PhotosRefreshOpportunity(
            wantsRefresh: { true },
            hasBacklog: { deferred },
            nextProcessingEarliestDate: { earliestDate },
            connect: { true },
            deliverWithMode: { allowLarge in
                allowLargeValues.append(allowLarge)
                deferred = true
                return true
            },
            release: {}
        )
        refresh.register()
        let ok = await refresh.runForTesting(photosOnly: false)
        XCTAssertTrue(ok)
        XCTAssertEqual(allowLargeValues, [false])
        let processing = requests.compactMap { $0 as? BGProcessingTaskRequest }
        XCTAssertEqual(processing.count, 1, "app refresh must submit BGProcessingTask after Photos marks deferred backlog")
        XCTAssertNil(processing.first?.earliestBeginDate)

        // Cooldown date flows to BGProcessingTaskRequest.earliestBeginDate.
        let future = Date().addingTimeInterval(600)
        earliestDate = future
        requests.removeAll()
        await refresh.scheduleAsync()
        let cooled = requests.compactMap { $0 as? BGProcessingTaskRequest }.first
        XCTAssertEqual(cooled?.earliestBeginDate, future)
    }

    /// While a launch check has stopped or held the app, it asks iOS for no background time.
    @MainActor
    func testAStoppedOrHeldLaunchCheckAsksForNoRefreshTime() async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        rig.addMeetings(count: 1)
        await rig.harness.setUpAndConfirm()
        XCTAssertTrue(rig.harness.engine.wantsBackgroundRefresh)
        let suite = "CalendarDeliveryTests.age.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let ageStore = AgeSignalStore(suiteName: suite)
        var submitted = 0
        for outcome in [AgeSignalOutcome.stopped, .held, .run] {
            ageStore.saveOutcome(outcome)
            let refresh = CalendarBackgroundRefresh(
                engine: rig.harness.engine, registrationStandIn: { true }, submitter: { _ in submitted += 1 },
                ageGate: AgeSignalGate(isEnabled: true, store: ageStore)
            )
            refresh.register()
            await refresh.scheduleAsync()
        }
        XCTAssertEqual(submitted, 1, "only the settled check asks")
    }

    @MainActor
    func testTheIOSConfigurationAsksForFullAccessOnlyAndPermitsTheRefreshTask() throws {
        let info = Bundle(for: CalendarTransferHolder.self)
        XCTAssertNotNil(info.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription"))
        XCTAssertNil(info.object(forInfoDictionaryKey: "NSCalendarsWriteOnlyAccessUsageDescription"))
        let permitted = info.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        XCTAssertTrue(permitted?.contains(CalendarBackgroundRefresh.identifier) == true)
        XCTAssertTrue(permitted?.contains(CalendarBackgroundRefresh.photosProcessingIdentifier) == true)
        XCTAssertTrue(permitted?.contains(CalendarBackgroundRefresh.syncProcessingIdentifier) == true)
        XCTAssertFalse(permitted?.contains("app.solstone.swift.import-upload.*") == true)
        let modes = info.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        XCTAssertTrue(modes?.contains("fetch") == true)
    }
}

// MARK: rig

/// How often the queue was let go with a switch-off still owed. Right once a look has read every file the queue could
/// send, and never while there is one it couldn't.
@MainActor
final class CalendarHoldReleases {
    var whileOwed = 0
}

/// The calendar engine over a fake calendar, delivering through a real transfer engine and spool
/// to a stub journal.
@MainActor
final class CalendarDeliveryRig {
    let root: URL
    let harness: CalendarHarness
    let engine: TransferEngine
    let mirror: TransferStatusMirror
    let holder: CalendarTransferHolder
    let gate: SourceCapabilityGate
    let resolver: CalendarStubResolver
    let report: CalendarReportBox
    let mobile: MobileSegmentTransferHolder
    let watch: WatchUploaderHolder
    let share: ShareTransferHolder
    let uploader: MobileSegmentUploader
    let releases = CalendarHoldReleases()
    private var nextMeeting = 0

    nonisolated static func endpoint(credential: String) -> TransferResolvedEndpoint {
        TransferResolvedEndpoint(
            baseURL: URL(string: "http://127.0.0.1:7071")!,
            port: 7071,
            dispatchOwner: TransferDispatchOwner(
                pairingGeneration: 1,
                ownerID: UUID(uuidString: "00000000-0000-0000-0000-00000000C0DE")!,
                credentialCID: credential
            )
        )
    }

    nonisolated static func manifest(sourceKey: String) -> TransferManifest {
        TransferManifest(
            itemID: UUID(),
            source: sourceKey,
            createdAt: Date(),
            priority: TransferPriorityInputs(basePriority: .low, sourceKey: sourceKey),
            payloadParts: [],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest")
        )
    }

    convenience init(capabilities: [String]) async throws {
        try await self.init(report: .read(version: "2.1.0", capabilities: capabilities))
    }

    init(report initial: JournalStatusReport, bodyBuilder: TransferBodyBuilder? = nil) async throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("CalendarDelivery-\(UUID().uuidString)", isDirectory: true)
        let resolver = CalendarStubResolver(.available(Self.endpoint(credential: "journal-a")))
        let report = CalendarReportBox(initial)
        self.resolver = resolver
        self.report = report
        self.gate = CalendarTransfer.makeGate(
            read: { _ in report.read() },
            isCurrent: { await resolver.isCurrent($0) },
            retryDelay: .milliseconds(100)
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CalendarIngestURLProtocol.self]
        self.mirror = TransferStatusMirror()
        self.engine = TransferEngine(
            spool: TransferSpool(rootURL: self.root.appendingPathComponent("Transfers", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: configuration),
            endpointResolver: resolver,
            pacer: TransferPacer(defaults: TransferPacerDefaults(ladderSeconds: [1], maxDelay: 300)),
            statusMirror: self.mirror,
            bodyBuilder: bodyBuilder ?? DefaultTransferBodyBuilder.build,
            sourceGate: SafariBrowserSourceGate(calendar: self.gate)
        )
        let holder = CalendarTransferHolder(transferEngine: self.engine, mirror: self.mirror)
        self.holder = holder
        let releases = self.releases
        let engine = self.engine
        let gate = self.gate
        await self.gate.connect(
            wake: { await engine.kick() },
            publish: { capability in Task { @MainActor in holder.capability = capability } }
        )
        self.uploader = MobileSegmentUploader(
            transferEngine: self.engine,
            store: MobileSegmentStore(rootURL: self.root.appendingPathComponent("mobile", isDirectory: true)),
            clock: MockObserverClock()
        )
        self.mobile = MobileSegmentTransferHolder(transferEngine: self.engine, mirror: self.mirror, uploader: self.uploader)
        self.watch = WatchUploaderHolder(transferEngine: self.engine, mirror: self.mirror)
        self.share = ShareTransferHolder(
            transferEngine: self.engine,
            mirror: self.mirror,
            store: ShareImportStore(cacheRootURL: self.root.appendingPathComponent("share", isDirectory: true))
        )
        self.harness = CalendarHarness(
            now: CalendarFixtures.instant(CalendarSourceEngineTests.start),
            delivery: CalendarTransferDelivery(engine: self.engine, stagingURL: self.root.appendingPathComponent("staging", isDirectory: true)),
            dependencies: { harness in
                CalendarSourceEngine.Dependencies(
                    now: { [weak harness] in harness?.now ?? Date() },
                    timeZone: { [weak harness] in harness?.provider.deviceTimeZone ?? .current },
                    delivery: { (holder.notesWaiting, holder.notesNeedingAttention, holder.waitingForJournalUpdate) },
                    deliveryChanged: { Task { await holder.refreshNoteCounts() } },
                    holdSending: { [weak harness] in
                        if $0 == .off, harness?.engine.document.switchOffOwed == true { releases.whileOwed += 1 }
                        holder.sendingHeld($0)
                        await gate.hold($0 != .off)
                    }
                )
            }
        )
        self.harness.provider.addCalendar("cal-work", title: "Work")
        let harness = self.harness
        holder.importFilesNotYetQueued = { [weak harness] in harness?.engine.importFilesNotYetQueued ?? 0 }
        holder.importFilesHeld = { [weak harness] in harness?.engine.importFilesHeld ?? 0 }
        try await self.engine.start()
        await self.engine.registerDeliveredHook(sourceKey: CalendarTransfer.sourceKey) { [weak self] _, _ in
            await MainActor.run {
                self?.harness.engine.deliveryProgressed()
            }
        }
        await self.engine.registerAttentionHook(sourceKey: CalendarTransfer.sourceKey) { [weak self] _ in
            await MainActor.run {
                self?.harness.engine.deliveryProgressed()
            }
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: self.root)
    }

    func addMeetings(count: Int) {
        for _ in 0..<count {
            let index = self.nextMeeting
            self.nextMeeting += 1
            self.harness.provider.events.append(CalendarSourceEngineTests.meeting(
                "DELIVER-\(index)",
                title: "meeting \(index)",
                CalendarFixtures.at(2026, 10, 22 + index, 9, 0),
                lastModified: "2026-10-1\(index)T10:00:00-06:00"
            ))
        }
    }

    /// Reads the capability for the current endpoint once, as a waiting calendar file would.
    func prime() async throws -> Bool {
        let endpoint = Self.endpoint(credential: "journal-a")
        _ = await self.gate.admits(manifest: Self.manifest(sourceKey: "calendar"), endpoint: endpoint)
        try await self.waitFor("calendar status") { self.holder.capability != .unknown }
        return self.holder.capability == .listed
    }

    func waitFor(
        _ label: String,
        timeout: Duration = .seconds(10),
        _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("timed out waiting for \(label)")
        throw CancellationError()
    }
}

/// Lets a body builder change the pairing mid-send.
nonisolated final class CalendarRigBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _resolver: CalendarStubResolver?
    private var _report: CalendarReportBox?
    private var _repaired = false

    var resolver: CalendarStubResolver? {
        get { self.lock.withLock { self._resolver } }
        set { self.lock.withLock { self._resolver = newValue } }
    }

    var report: CalendarReportBox? {
        get { self.lock.withLock { self._report } }
        set { self.lock.withLock { self._report = newValue } }
    }

    var repaired: Bool {
        self.lock.withLock { self._repaired }
    }

    func repair() {
        self.lock.withLock {
            guard !self._repaired else { return }
            self._repaired = true
            self._resolver?.set(.available(CalendarDeliveryRig.endpoint(credential: "journal-b")))
            self._report?.set(.read(version: "2.0.9", capabilities: []))
        }
    }
}

nonisolated final class CalendarReportBox: Sendable {
    private let state: OSAllocatedUnfairLock<(report: JournalStatusReport, reads: Int)>

    init(_ report: JournalStatusReport) {
        self.state = OSAllocatedUnfairLock(initialState: (report, 0))
    }

    var reads: Int { self.state.withLock { $0.reads } }

    func read() -> JournalStatusReport {
        self.state.withLock {
            $0.reads += 1
            return $0.report
        }
    }

    func set(_ report: JournalStatusReport) {
        self.state.withLock { $0.report = report }
    }
}

nonisolated final class CalendarStubResolver: TransferEndpointResolver, Sendable {
    private let state: OSAllocatedUnfairLock<TransferEndpointResolution>

    init(_ resolution: TransferEndpointResolution) {
        self.state = OSAllocatedUnfairLock(initialState: resolution)
    }

    func set(_ resolution: TransferEndpointResolution) {
        self.state.withLock { $0 = resolution }
    }

    func resolve(_ descriptor: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        self.state.withLock { $0 }
    }

    func isCurrent(_ endpoint: TransferResolvedEndpoint) async -> Bool {
        self.state.withLock { $0 } == .available(endpoint)
    }
}

/// A stub journal: answers status reads and ingest uploads, and records what it was sent.
nonisolated final class CalendarIngestURLProtocol: URLProtocol, @unchecked Sendable {
    struct Request: Sendable {
        let envelopeData: Data?

        init(body: Data) {
            let text = String(decoding: body, as: UTF8.self)
            if let range = text.range(of: "name=\"envelope\"\r\n\r\n"),
               let end = text[range.upperBound...].range(of: "\r\n--")
            {
                self.envelopeData = Data(text[range.upperBound..<end.lowerBound].utf8)
            } else {
                self.envelopeData = nil
            }
        }

        var envelope: [String: Any]? {
            self.envelopeData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }

        var fileName: String? {
            (self.envelope?["files"] as? [[String: Any]])?.first?["submitted"] as? String
        }
    }

    private struct State {
        var calendar: [Request] = []
        var watch = 0
        var failWatch = 0
        var answer = "ok"
        var status: (Int, Data) = (200, Data(#"{"version":{"current":"2.1.0"}}"#.utf8))
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func reset() {
        self.state.withLock { $0 = State() }
    }

    static var calendarRequests: [Request] { self.state.withLock { $0.calendar } }
    static var watchRequests: Int { self.state.withLock { $0.watch } }
    static var answer: String {
        get { self.state.withLock { $0.answer } }
        set { self.state.withLock { $0.answer = newValue } }
    }
    static var failFirstWatchAttempts: Int {
        get { self.state.withLock { $0.failWatch } }
        set { self.state.withLock { $0.failWatch = newValue } }
    }
    static var statusBody: (Int, Data) {
        get { self.state.withLock { $0.status } }
        set { self.state.withLock { $0.status = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "127.0.0.1"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body = Self.body(of: self.request)
        let statusCode: Int
        let data: Data
        if self.request.url?.path == "/api/system/status" {
            (statusCode, data) = Self.statusBody
        } else {
            let parsed = Request(body: body)
            if parsed.envelope?["source"] as? String == "calendar" {
                Self.state.withLock { $0.calendar.append(parsed) }
                switch Self.answer {
                case "segment_removed":
                    (statusCode, data) = (500, Data(#"{"status":"failed","error":"Ingest request failed","reason_code":"segment_removed"}"#.utf8))
                case "calendar_note_invalid":
                    (statusCode, data) = (400, Data(#"{"status":"failed","error":"Ingest request refused","reason_code":"calendar_note_invalid","detail":"line 1"}"#.utf8))
                default:
                    (statusCode, data) = (200, transferTestMatchingReceipt(body: body, contentType: self.request.value(forHTTPHeaderField: "Content-Type"), status: Self.answer))
                }
            } else {
                let fail = Self.state.withLock { state -> Bool in
                    state.watch += 1
                    guard state.failWatch > 0 else { return false }
                    state.failWatch -= 1
                    return true
                }
                (statusCode, data) = fail
                    ? (500, Data(#"{"status":"failed"}"#.utf8))
                    : (200, transferTestMatchingReceipt(body: body, contentType: self.request.value(forHTTPHeaderField: "Content-Type")))
            }
        }
        let response = HTTPURLResponse(url: self.request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: data)
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4_096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4_096)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

@MainActor
final class CalendarFinishSyncingHandle: FinishSyncingTaskHandle {
    var isCancelled = false
    private(set) var completedSuccess: Bool?

    func setProgressTotal(_ total: Int) {}
    func setProgressCompleted(_ completed: Int) {}
    func updateTitle(_ title: String, subtitle: String) {}
    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void) {}

    func complete(success: Bool) {
        self.completedSuccess = success
    }
}

@MainActor
final class CalendarNoScheduling: FinishSyncingScheduling {
    func register(identifier: String, launchHandler: @escaping @MainActor (any FinishSyncingTaskHandle) -> Void) -> Bool {
        true
    }

    func submit(identifier: String, title: String, subtitle: String) async throws {}
}
