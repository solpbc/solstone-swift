// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import Foundation
import os
import SolstoneSPL
import XCTest

/// In the background no request runs without either valid background time or a running reason.
/// "Cut" means ended, not only cancelled, and is looked at right after the step itself. All of it
/// happens in the background unless a test says otherwise.
final class LoopbackReasonTests: XCTestCase {
    private let time = LoopbackFakeTime()
    private let notes = OSAllocatedUnfairLock<[LoopbackGuard.Note]>(initialState: [])
    private var server: FenceServer!
    private var sut: LoopbackGuard!
    private var session: URLSession!
    private var passes: [LoopbackGuard.Pass] = []
    private var directories: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        self.server = try FenceServer(page: "ok")
        let port = Int(try await self.server.start())
        let notes = self.notes
        self.sut = LoopbackGuard(
            isOurs: { _ in true },
            time: self.time.time,
            allowsAnyPort: false,
            note: { note in notes.withLock { $0.append(note) } }
        )
        _ = self.sut.bound(port: port)
        self.sut.appMoved(toBackground: false)
        self.sut.appMoved(toBackground: true)
        self.session = URLSession(configuration: .ephemeral)
    }

    override func tearDown() async throws {
        self.session.invalidateAndCancel()
        self.server.stop()
        self.passes = []
        for directory in self.directories { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    // MARK: Time is called

    @MainActor
    func test01AnUploadGoesOnAfterTheCallWhileAReasonRuns() async throws {
        let reason = self.sut.reason(.export)
        reason.begin()
        let upload = try await self.upload()
        self.time.call()
        XCTAssertEqual(upload.state, .running, "it was cut although a reason ran")
        XCTAssertEqual(self.time.ended, [1])
        XCTAssertEqual(self.notes.withLock { $0 }, [.timeCalled(hasReason: true)])
        await self.settle()
        XCTAssertEqual(upload.state, .running)
        XCTAssertEqual(self.time.ended, [1], "the time was given back twice")
    }

    @MainActor
    func test02ARequestAfterTheCallStartsOnAReasonAndIOSIsNotAskedAgain() async throws {
        let reason = self.sut.reason(.finishSyncing)
        reason.begin()
        try await self.callTime(hasReason: true)
        let next = try await self.upload()
        XCTAssertEqual(next.state, .running)
        XCTAssertEqual(self.time.asked, 1, "iOS was asked again after it had called time")
    }

    @MainActor
    func test03WithoutAReasonTheCallCutsAndTheNextIsRefused() async throws {
        let upload = try await self.upload()
        self.time.call()
        XCTAssertEqual(upload.state, .completed)
        XCTAssertEqual(self.time.ended, [1])
        await self.assertRefused("after the call")
        await self.settle()
        await self.assertRefused("and later")
        XCTAssertEqual(self.time.asked, 1, "iOS was asked again after it had called time")
    }

    @MainActor
    func test04OnlyTheFrontLetsIOSBeAskedAgain() async throws {
        try await self.callTime()
        self.sut.appMoved(toBackground: false)
        self.sut.appMoved(toBackground: true)
        let upload = try await self.upload()
        XCTAssertEqual(self.time.asked, 2)
        self.time.call()
        XCTAssertEqual(upload.state, .completed)

        let reason = self.sut.reason(.export)
        reason.begin()
        reason.end()
        await self.assertRefused("a reason has come and gone in the background")
        XCTAssertEqual(self.time.asked, 2)
    }

    /// A call that reaches the app in front cuts all of it, and the next request asks again.
    @MainActor
    func test04bACallInFrontLeavesNothingBehind() async throws {
        self.sut.appMoved(toBackground: false)
        let reason = self.sut.reason(.export)
        reason.begin()
        let upload = try await self.upload()
        self.time.call()
        XCTAssertEqual(upload.state, .completed)
        reason.end()
        _ = try await self.upload()
        XCTAssertEqual(self.time.asked, 2)
    }

    // MARK: A reason ends

    @MainActor
    func test05TheEndOfAReasonCutsAndRefusesInThatStep() async throws {
        try await self.callTime()
        let reason = self.sut.reason(.export)
        reason.begin()
        let upload = try await self.upload()
        let pass = try await self.sut.pass(for: self.request("/hang/late").url)
        reason.end()
        XCTAssertEqual(upload.state, .completed)
        XCTAssertNil(self.start("/hang/late", with: pass), "it started after the reason it was let through on")
        XCTAssertTrue(LoopbackGuard.isBecauseTimeWasCalled(pass.refusal))

        // Nor on the next one, which it wasn't let through on.
        let next = self.sut.reason(.export)
        next.begin()
        XCTAssertNil(self.start("/hang/late", with: pass))
        next.end()

        // In front nothing is cut, and it is `start` that looks once more.
        self.sut.appMoved(toBackground: false)
        self.time.isGranted = false
        let last = self.sut.reason(.export)
        last.begin()
        let again = try await self.sut.pass(for: self.request("/hang/again").url)
        last.end()
        XCTAssertNil(self.start("/hang/again", with: again), "it started with neither time nor a reason")
    }

    /// iOS ends the work just as it ends by itself. Neither goes on while a request is still ending.
    @MainActor
    func test05bASecondEndAtTheSameTimeWaitsAsWell() async throws {
        try await self.callTime()
        let reason = self.sut.reason(.export)
        reason.begin()
        try await self.assertASecondEndWaits { reason.end() }
    }

    /// The same for a recording, which the system and the app can end at the same time.
    @MainActor
    func test05cASecondEndOfARecordingAtTheSameTimeWaitsAsWell() async throws {
        try await self.callTime()
        let microphone = MicrophoneReason(loopback: self.sut)
        microphone.starts()
        microphone.runs()
        try await self.assertASecondEndWaits { microphone.stops() }
        microphone.starts()
        microphone.runs()
        XCTAssertEqual(self.sut.reasons, [.recording], "it doesn't count again")
        microphone.stops()
        XCTAssertEqual(self.sut.reasons, [])
    }

    @MainActor
    private func assertASecondEndWaits(line: UInt = #line, _ end: @escaping @Sendable () -> Void) async throws {
        let pass = try await self.sut.pass(for: self.request("/hang/slow").url)
        let started = self.sut.start(self.request("/hang/slow"), with: pass) { _ in StuckTask() }
        let slow = try XCTUnwrap(started, line: line)
        // It ends only once the second end is waiting for it too.
        slow.endsAfterSecondCancel = true
        let first = Task.detached { end() }
        try await self.waitUntil { slow.isCancelled }
        XCTAssertEqual(slow.state, .running, line: line)
        end()
        XCTAssertEqual(slow.state, .completed, "the second end went on while it was still ending", line: line)
        slow.isStuck = false
        await first.value
    }

    @MainActor
    func test06WithoutACallOnlyThatWithoutTimeIsCut() async throws {
        let reason = self.sut.reason(.finishSyncing)
        reason.begin()
        self.time.isGranted = false
        let without = try await self.upload("without")
        self.time.isGranted = true
        let with = try await self.upload("with")
        XCTAssertEqual(self.time.asked, 2, "a request didn't ask for time because a reason ran")
        reason.end()
        XCTAssertEqual(without.state, .completed)
        XCTAssertEqual(with.state, .running, "it was cut although it held time")
    }

    @MainActor
    func test07NothingIsCutWhileAnotherReasonRuns() async throws {
        try await self.callTime()
        let first = self.sut.reason(.finishSyncing)
        let second = self.sut.reason(.export)
        first.begin()
        second.begin()
        let upload = try await self.upload()
        first.end()
        XCTAssertEqual(upload.state, .running)
        second.end()
        XCTAssertEqual(upload.state, .completed)
    }

    @MainActor
    func test08LeavingTheFrontCutsWhatHasNeither() async throws {
        try await self.callTime()
        let reason = self.sut.reason(.backgroundGrant)
        reason.begin()
        let upload = try await self.upload()
        self.sut.appMoved(toBackground: false)
        reason.end()
        XCTAssertEqual(upload.state, .running, "it was cut in front")
        let held = try await self.upload("held")
        self.sut.appMoved(toBackground: true)
        XCTAssertEqual(upload.state, .completed)
        XCTAssertEqual(held.state, .running, "it was cut although it held time")
    }

    // MARK: Recording

    @MainActor
    func test09AnInterruptionCutsBeforeItsCallbackReturns() async throws {
        try await self.callTime()
        let (recorder, engine, center, sound) = self.recorder()
        let heard = OSAllocatedUnfairLock(initialState: 0)
        recorder.onInterruption = { _ in heard.withLock { $0 += 1 } }
        try await self.start(recorder)
        XCTAssertTrue(engine.isRunning)
        let upload = try await self.upload()
        let state = self.whileTheMainThreadIsBusy(upload) {
            center.post(
                name: AVAudioSession.interruptionNotification,
                object: sound,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
        }
        XCTAssertEqual(state, .completed)
        XCTAssertEqual(heard.withLock { $0 }, 0, "the main actor had already heard of it")
        XCTAssertTrue(engine.isRunning)
        _ = try await recorder.stop()
    }

    @MainActor
    func test09bAfterACallARecordingCountsOnlyFromItsNextStart() async throws {
        for next in ["resume", "restart", "start"] {
            self.sut.appMoved(toBackground: false)
            self.sut.appMoved(toBackground: true)
            let (recorder, _, _, _) = self.recorder()
            try await self.start(recorder)
            let upload = try await self.upload(next)
            self.notes.withLock { $0 = [] }
            self.time.call()
            XCTAssertEqual(upload.state, .completed, next)
            XCTAssertEqual(self.notes.withLock { $0 }, [.timeCalled(hasReason: true)], "the log doesn't tell of the recording")
            await self.assertRefused("\(next): still recording")
            _ = try await recorder.rotate(to: self.audioURL(), segmentID: UUID(), sessionID: UUID())
            await self.assertRefused("\(next): after a new segment")

            switch next {
            case "resume": try await recorder.resume()
            case "restart": try await recorder.restart()
            default:
                _ = try await recorder.stop()
                try await self.start(recorder)
            }
            let after = try await self.upload("after-\(next)")
            XCTAssertEqual(after.state, .running, next)
            // The short pause at a new segment doesn't end it.
            _ = try await recorder.rotate(to: self.audioURL(), segmentID: UUID(), sessionID: UUID())
            XCTAssertEqual(after.state, .running, "\(next): a new segment cut it")
            _ = try await recorder.stop()
            XCTAssertEqual(after.state, .completed, next)
        }
    }

    /// The engine takes a moment to start, and the system can report an end meanwhile.
    @MainActor
    func test09cAnInterruptionWhileTheEngineStartsCountsForThatStart() async throws {
        for next in ["start", "resume", "restart"] {
            let (recorder, engine, center, sound) = self.recorder()
            if next != "start" { try await self.start(recorder) }
            if next == "resume" { await recorder.pause() }
            engine.onStart = {
                center.post(
                    name: AVAudioSession.interruptionNotification,
                    object: sound,
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
                )
            }
            switch next {
            case "start": try await self.start(recorder)
            case "resume": try await recorder.resume()
            default: try await recorder.restart()
            }
            XCTAssertEqual(self.sut.reasons, [], "\(next): it counts although the microphone was taken")
            engine.onStart = nil
            try await recorder.restart()
            XCTAssertEqual(self.sut.reasons, [.recording], next)
            _ = try await recorder.stop()
            XCTAssertEqual(self.sut.reasons, [], next)
        }
    }

    @MainActor
    func test10AStoppedRecordingCutsBeforeTheEngineStops() async throws {
        try await self.callTime()
        for end in ["stop", "pause", "restart"] {
            let (recorder, engine, _, _) = self.recorder()
            try await self.start(recorder)
            let upload = try await self.upload(end)
            var states: [URLSessionTask.State] = []
            engine.onStop = { states.append(upload.state) }
            switch end {
            case "stop": _ = try await recorder.stop()
            case "pause": await recorder.pause()
            default: try await recorder.restart()
            }
            XCTAssertEqual(states.first, .completed, "\(end): the engine stopped first")
            engine.onStop = nil
            _ = try await recorder.stop()
        }
        for name in [Notification.Name.AVAudioEngineConfigurationChange, AVAudioSession.mediaServicesWereResetNotification] {
            let (recorder, engine, center, _) = self.recorder()
            try await self.start(recorder)
            let upload = try await self.upload("fault")
            let object = name == .AVAudioEngineConfigurationChange ? engine : nil
            let state = self.whileTheMainThreadIsBusy(upload) { center.post(name: name, object: object) }
            XCTAssertEqual(state, .completed, name.rawValue)
            _ = try await recorder.stop()
        }
    }

    // MARK: Finish syncing and export

    @MainActor
    func test11FinishSyncingEndsItsRequestsBeforeItReports() async throws { try await self.checkReport(of: self.finishSyncing()) }

    @MainActor
    func test12FinishSyncingEndsItsRequestsOnTheThreadIOSCallsOn() async throws { try await self.checkExpiry(of: self.finishSyncing()) }

    @MainActor
    func test13AnExportEndsItsRequestsBeforeItReports() async throws { try await self.checkReport(of: self.export()) }

    @MainActor
    func test14AnExportEndsItsRequestsOnTheThreadIOSCallsOn() async throws { try await self.checkExpiry(of: self.export()) }

    @MainActor
    private struct Continued {
        let gate: Gate
        let isSustaining: @MainActor () -> Bool
        let run: @MainActor (any FinishSyncingTaskHandle) async -> Void
    }

    @MainActor
    private func finishSyncing() -> Continued {
        let gate = Gate()
        let coordinator = FinishSyncingCoordinator(
            totals: { (failed: 0, pending: gate.isOpen ? 0 : 1) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: { await gate.pass() },
            setPacingMode: { _ in },
            isConnected: { true },
            disconnect: {},
            settleInterval: .milliseconds(5),
            loopback: self.sut
        )
        return Continued(gate: gate, isSustaining: { coordinator.isSustainingBackground }, run: { await coordinator.runTask($0) })
    }

    @MainActor
    private func export() -> Continued {
        let gate = Gate()
        let coordinator = ExportBackgroundDownloadCoordinator(
            activeTarget: {
                ExportBackgroundDownloadTarget(
                    exportID: "made-up", filename: "made-up.zip", bytesWritten: 1, bytesTotal: 2,
                    phase: gate.isOpen ? "saved" : "transferring"
                )
            },
            isConnected: { true },
            onExpirePause: {},
            settleInterval: .milliseconds(5),
            loopback: self.sut
        )
        return Continued(gate: gate, isSustaining: { coordinator.isSustainingBackground }, run: { await coordinator.runTask($0) })
    }

    @MainActor
    private func checkReport(of work: Continued, line: UInt = #line) async throws {
        try await self.callTime()
        let handle = SpyContinuedTask()
        let running = Task { await work.run(handle) }
        try await self.waitUntil { self.sut.reasons.count == 1 }
        let upload = try await self.upload()
        let pass = try await self.sut.pass(for: self.request("/hang/late").url)
        var state: URLSessionTask.State?
        var isSustaining: Bool?
        var late: URLSessionTask?
        handle.onComplete = {
            state = upload.state
            isSustaining = work.isSustaining()
            late = self.start("/hang/late", with: pass)
        }
        XCTAssertTrue(work.isSustaining(), line: line)
        XCTAssertEqual(upload.state, .running, line: line)
        work.gate.isOpen = true
        await running.value
        XCTAssertEqual(state, .completed, "it reported with a request running", line: line)
        XCTAssertEqual(isSustaining, false, line: line)
        XCTAssertNil(late, "a request started as it reported", line: line)
        XCTAssertEqual(handle.completions, 1, line: line)
        XCTAssertEqual(self.sut.reasons, [], line: line)
    }

    @MainActor
    private func checkExpiry(of work: Continued, line: UInt = #line) async throws {
        try await self.callTime()
        let handle = SpyContinuedTask()
        let running = Task { await work.run(handle) }
        try await self.waitUntil { self.sut.reasons.count == 1 }
        let upload = try await self.upload()
        let state = self.whileTheMainThreadIsBusy(upload) { handle.expire() }
        XCTAssertEqual(state, .completed, line: line)
        XCTAssertTrue(work.isSustaining(), "the main actor wasn't busy", line: line)
        XCTAssertEqual(handle.completions, 0, line: line)
        await running.value
        XCTAssertEqual(handle.completions, 1, line: line)
        XCTAssertEqual(self.sut.reasons, [], line: line)
    }

    // MARK: Background grants

    @MainActor
    func test15ARefreshEndsBothItsGrants() async throws { try await self.checkGrants(isRefresh: true) }

    @MainActor
    func test16SyncProcessingEndsItsGrant() async throws { try await self.checkGrants(isRefresh: false) }

    /// Each ended by the work itself and by iOS, alone and with a grant of another run beside it.
    @MainActor
    private func checkGrants(isRefresh: Bool) async throws {
        let rig = try await CalendarDeliveryRig(capabilities: ["calendar_notes"])
        await rig.harness.engine.launch()
        try await self.callTime()
        for (isExpired, hasOther) in [(false, false), (false, true), (true, false), (true, true)] {
            let what = "expired \(isExpired), another run \(hasOther)"
            let gate = Gate()
            var upload: URLSessionTask?
            // The last thing the work does before it reports.
            var atTheEnd: URLSessionTask.State?
            let ledger = BackgroundTunnelGrantLedger(
                connectForRefresh: { onStartDial in
                    onStartDial()
                    return true
                },
                currentVerifiedEpoch: { 1 },
                isTunnelConnected: { true },
                disconnectOwnedTunnel: { atTheEnd = upload?.state },
                isInBackground: { true },
                loopback: self.sut
            )
            let refresh = CalendarBackgroundRefresh(
                engine: rig.harness.engine,
                registrationStandIn: { true },
                asyncSubmitter: { _ in }
            )
            refresh.sync = BackgroundSyncOpportunity(
                canSync: { true },
                isBootstrapped: { true },
                hasBacklog: { true },
                bootstrap: {},
                drainLoop: {
                    await gate.pass()
                    return true
                },
                ledger: ledger
            )
            let tunnel = Self.tunnel()
            refresh.photos = PhotosRefreshOpportunity.make(
                tunnel: tunnel,
                wantsRefresh: { true },
                deliverWithMode: { _ in
                    await gate.pass()
                    return true
                },
                ledger: ledger
            )
            let other = UUID()
            if hasOther { ledger.reasons.begin(other) }

            let expiry = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
            let setExpiration: (@escaping @Sendable () -> Void) -> Void = { handler in expiry.withLock { $0 = handler } }
            let running = Task {
                isRefresh
                    ? await refresh.runForTesting(setExpiration: setExpiration)
                    : await refresh.runSyncProcessingForTesting(setExpiration: setExpiration)
            }
            let expected = (isRefresh ? 2 : 1) + (hasOther ? 1 : 0)
            try await self.waitUntil { self.sut.reasons.count == expected }
            XCTAssertEqual(self.sut.reasons.count, expected, what)
            let sent = try await self.upload()
            upload = sent

            if isExpired {
                let handler = try XCTUnwrap(expiry.withLock { $0 })
                let state = self.whileTheMainThreadIsBusy(sent) { handler() }
                XCTAssertEqual(state, hasOther ? .running : .completed, what)
            } else {
                gate.isOpen = true
            }
            _ = await running.value
            XCTAssertEqual(atTheEnd, hasOther ? .running : .completed, what)
            XCTAssertEqual(self.sut.reasons.count, hasOther ? 1 : 0, what)
            ledger.reasons.end(other)
            XCTAssertEqual(sent.state, .completed, what)
        }
    }

    // MARK: The app as it ships

    /// iOS can suspend the app while full location runs, without telling it.
    @MainActor
    func test17FullLocationIsNoReason() async throws {
        let directory = self.directory()
        let suite = "LoopbackReason.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = MockObserverClock()
        let provider = MockLocationProvider()
        provider.capability = .always(accuracy: .full)
        let uploader = MobileSegmentUploader(store: MobileSegmentStore(rootURL: directory), clock: clock)
        let location = LocationManager(
            provider: provider,
            mobileSegmentEngine: MobileSegmentEngine(uploader: uploader, clock: clock),
            clock: clock,
            defaults: defaults
        )
        let before = LoopbackGuard.shared.reasons.count
        await location.start(tier: .full)
        await self.settle()
        XCTAssertTrue(location.isSustainingBackground, "full location doesn't run, so this shows nothing")
        XCTAssertEqual(LoopbackGuard.shared.reasons.count, before, "location counts as a reason")
        await location.stop()
    }

    @MainActor
    func test19FinishSyncingIsWiredIn() async throws {
        try await self.checkWiring(of: .finishSyncing, run: try XCTUnwrap(SolstoneSwiftApp.reasonHandle).finishSyncing)
    }

    @MainActor
    func test20ExportIsWiredIn() async throws {
        try await self.checkWiring(of: .export, run: try XCTUnwrap(SolstoneSwiftApp.reasonHandle).export)
    }

    @MainActor
    func test21To23TheGrantsAreWiredIn() throws {
        let handle = try XCTUnwrap(SolstoneSwiftApp.reasonHandle)
        // Refresh and sync processing take theirs from one ledger.
        for grants in [handle.refreshGrants, handle.photoGrants] {
            let grants = try XCTUnwrap(grants)
            let grant = UUID()
            grants.begin(grant)
            XCTAssertEqual(LoopbackGuard.shared.reasons, [.backgroundGrant])
            grants.end(grant)
            XCTAssertEqual(LoopbackGuard.shared.reasons, [])
        }
    }

    @MainActor
    func test24RecordingIsWiredIn() throws {
        let microphone = try XCTUnwrap(SolstoneSwiftApp.reasonHandle?.microphone)
        microphone.starts()
        microphone.runs()
        XCTAssertEqual(LoopbackGuard.shared.reasons, [.recording])
        microphone.stops()
        XCTAssertEqual(LoopbackGuard.shared.reasons, [])
    }

    @MainActor
    private func checkWiring(
        of work: LoopbackGuard.Work,
        run: @escaping (any FinishSyncingTaskHandle) async -> Void,
        line: UInt = #line
    ) async throws {
        XCTAssertEqual(LoopbackGuard.shared.reasons, [], line: line)
        let handle = SpyContinuedTask()
        var seen: [LoopbackGuard.Work]?
        var atTheEnd: [LoopbackGuard.Work]?
        handle.onProgress = { if seen == nil { seen = LoopbackGuard.shared.reasons } }
        handle.onComplete = { atTheEnd = LoopbackGuard.shared.reasons }
        let running = Task { await run(handle) }
        try await self.waitUntil { seen != nil }
        handle.expire()
        await running.value
        XCTAssertEqual(seen, [work], line: line)
        XCTAssertEqual(atTheEnd, [], line: line)
    }

    // MARK: What can come in the wrong order

    @MainActor
    func test25AnEndedReasonNeverCountsAgain() async throws {
        let reason = self.sut.reason(.export)
        reason.end()
        reason.begin()
        XCTAssertEqual(self.sut.reasons, [])

        // iOS ends a grant that is still waiting for the last connection to be gone.
        let gate = Gate()
        let ledger = BackgroundTunnelGrantLedger(
            connectForRefresh: { onStartDial in
                onStartDial()
                return true
            },
            disconnectOwnedTunnel: { await gate.pass() },
            isInBackground: { true },
            loopback: self.sut
        )
        let first = UUID()
        _ = await ledger.acquire(grant: first)
        XCTAssertEqual(self.sut.reasons, [.backgroundGrant])
        let releasing = Task { await ledger.release(grant: first) }
        try await self.waitUntil { self.sut.reasons.isEmpty }
        let second = UUID()
        let acquiring = Task { await ledger.acquire(grant: second) }
        await self.settle()
        XCTAssertFalse(ledger.isUsingTunnel, "it wasn't waiting any more")
        ledger.reasons.end(second)
        gate.isOpen = true
        await releasing.value
        _ = await acquiring.value
        XCTAssertTrue(ledger.isUsingTunnel)
        XCTAssertEqual(self.sut.reasons, [], "a grant that iOS had ended counted")
    }

    @MainActor
    func test26WhatIsStillOpenOnTheReturnIsWrittenDown() async throws {
        let held = try await self.upload()
        self.sut.appMoved(toBackground: false)
        self.sut.appMoved(toBackground: true)
        XCTAssertEqual(self.notes.withLock { $0 }, [], "one with time of its own was written down")
        self.time.call()
        XCTAssertEqual(held.state, .completed)

        // One that doesn't end when it is cancelled.
        let reason = self.sut.reason(.export)
        reason.begin()
        let pass = try await self.sut.pass(for: self.request("/hang/stuck").url)
        self.passes.append(pass)
        let stuck = self.sut.start(self.request("/hang/stuck"), with: pass) { _ in StuckTask() }
        XCTAssertNotNil(stuck)
        let began = ContinuousClock.now
        reason.end()
        XCTAssertLessThan(began.duration(to: .now), .milliseconds(900), "it waited too long")
        self.notes.withLock { $0 = [] }
        self.sut.appMoved(toBackground: false)
        XCTAssertEqual(self.notes.withLock { $0 }, [.openOnReturn(1)])
        stuck?.isStuck = false
    }

    /// At once if a reason runs by now, else when one begins or the app is in front.
    @MainActor
    func testWhatWasRefusedWaitsForAReasonOrTheFront() async throws {
        try await self.callTime()
        let sut = try XCTUnwrap(self.sut)
        for what in ["already", "a reason", "the front", "cancelled"] {
            let reason = sut.reason(.export)
            if what == "already" { reason.begin() }
            let isDone = OSAllocatedUnfairLock(initialState: false)
            let waiting = Task {
                await sut.untilAllowedAgain()
                isDone.withLock { $0 = true }
            }
            await self.settle()
            XCTAssertEqual(isDone.withLock { $0 }, what == "already", what)
            switch what {
            case "a reason": reason.begin()
            case "the front": sut.appMoved(toBackground: false)
            case "cancelled": waiting.cancel()
            default: break
            }
            try await self.waitUntil { isDone.withLock { $0 } }
            XCTAssertTrue(isDone.withLock { $0 }, what)
            waiting.cancel()
            reason.end()
            if what == "the front" { sut.appMoved(toBackground: true) }
        }
    }

    // MARK: Helpers

    /// iOS calls time once, so that nothing is given any until the app has been in front.
    @MainActor
    private func callTime(hasReason: Bool = false, line: UInt = #line) async throws {
        let upload = try await self.upload("called")
        self.time.call()
        XCTAssertEqual(upload.state, hasReason ? .running : .completed, line: line)
    }

    private func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(self.server.port)\(path)")!)
        request.httpMethod = "PUT"
        return request
    }

    private func start(_ path: String, with pass: LoopbackGuard.Pass) -> URLSessionTask? {
        self.sut.start(self.request(path), with: pass) { self.session.uploadTask(with: $0, from: Data("made up".utf8)) }
    }

    /// One the server has received and leaves unanswered.
    private func upload(_ name: String = "one") async throws -> URLSessionTask {
        let path = "/hang/\(name)-\(UUID().uuidString)"
        let pass = try await self.sut.pass(for: self.request(path).url)
        self.passes.append(pass)
        let task = try XCTUnwrap(self.start(path, with: pass))
        try await self.waitUntil { self.server.count(of: path) == 1 }
        XCTAssertEqual(self.server.count(of: path), 1)
        return task
    }

    private func assertRefused(_ message: String, line: UInt = #line) async {
        do {
            self.passes.append(try await self.sut.pass(for: self.request("/hang/refused").url))
            XCTFail("let through: \(message)", line: line)
        } catch {
            XCTAssertTrue(LoopbackGuard.isBecauseTimeWasCalled(error), message, line: line)
        }
    }

    /// Calls it on another thread, as iOS can, and says how `task` stood as the call returned.
    @MainActor
    private func whileTheMainThreadIsBusy(_ task: URLSessionTask, _ call: @escaping @Sendable () -> Void) -> URLSessionTask.State? {
        let state = OSAllocatedUnfairLock<URLSessionTask.State?>(initialState: nil)
        let isDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            call()
            state.withLock { $0 = task.state }
            isDone.signal()
        }
        XCTAssertEqual(isDone.wait(timeout: .now() + 5), .success, "it waited for the main thread")
        return state.withLock { $0 }
    }

    @MainActor
    private func recorder() -> (LiveObserverRecorder, WatchedEngine, NotificationCenter, SilentSession) {
        let engine = WatchedEngine()
        let center = NotificationCenter()
        let sound = SilentSession()
        let recorder = LiveObserverRecorder(
            engine: engine,
            captureNode: engine.mainMixerNode,
            session: sound,
            notificationCenter: center,
            journalEventsDirectory: self.directory(),
            loopback: self.sut
        )
        return (recorder, engine, center, sound)
    }

    @MainActor
    private func start(_ recorder: LiveObserverRecorder) async throws {
        _ = try await recorder.start(url: self.audioURL(), segmentID: UUID(), sessionID: UUID(), mode: .meeting)
    }

    private func audioURL() -> URL { self.directory().appendingPathComponent("audio.m4a") }

    private func directory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LoopbackReason-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directories.append(directory)
        return directory
    }

    /// The ledger is given, so nothing asks it for a connection.
    @MainActor
    private static func tunnel() -> TunnelManager {
        TunnelManager(
            transport: MockCFTunnelTransport(),
            endpointCache: EndpointCache(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
            loadPairing: { nil }, savePairing: { _ in }, deletePairing: {}
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }
}

/// Stands in for iOS.
nonisolated final class LoopbackFakeTime: Sendable {
    private struct State {
        var isGranted = true
        var asked = 0
        var ended: [Int] = []
        var timeCalled: (@MainActor @Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    var isGranted: Bool {
        get { self.state.withLock { $0.isGranted } }
        set { self.state.withLock { $0.isGranted = newValue } }
    }
    /// Also those it gave none.
    var asked: Int { self.state.withLock { $0.asked } }
    var ended: [Int] { self.state.withLock { $0.ended } }

    @MainActor func call() { self.state.withLock { $0.timeCalled }?() }

    var time: LoopbackBackgroundTime {
        LoopbackBackgroundTime(system: .init(
            begin: { timeCalled in
                self.state.withLock { state in
                    state.asked += 1
                    guard state.isGranted else { return nil }
                    state.timeCalled = timeCalled
                    return state.asked
                }
            },
            end: { id in self.state.withLock { $0.ended.append(id) } }
        ))
    }
}

/// Holds work back until it is opened, or its task is cancelled.
@MainActor
private final class Gate {
    var isOpen = false
    func pass() async {
        while !self.isOpen, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

@MainActor
private final class SpyContinuedTask: FinishSyncingTaskHandle {
    var isCancelled = false
    var onProgress: (() -> Void)?
    var onComplete: (() -> Void)?
    private(set) var completions = 0
    nonisolated private let handler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    func setProgressTotal(_ total: Int) { self.onProgress?() }
    func setProgressCompleted(_ completed: Int) {}
    func updateTitle(_ title: String, subtitle: String) {}
    func setExpirationHandler(_ handler: @escaping @Sendable () -> Void) { self.handler.withLock { $0 = handler } }
    func complete(success: Bool) {
        self.completions += 1
        self.onComplete?()
    }

    nonisolated func expire() { self.handler.withLock { $0 }?() }
}

/// Says so just before it starts or stops. Only the main thread does either here.
private nonisolated final class WatchedEngine: AVAudioEngine, @unchecked Sendable {
    nonisolated(unsafe) var onStop: (() -> Void)?
    nonisolated(unsafe) var onStart: (() -> Void)?
    override func start() throws {
        self.onStart?()
        try super.start()
    }
    override func stop() {
        self.onStop?()
        super.stop()
    }
    override func pause() {
        self.onStop?()
        super.pause()
    }
}

@MainActor
private final class SilentSession: ObserverAudioSession {
    var category: AVAudioSession.Category = .record
    func setCategory(_ category: AVAudioSession.Category, mode _: AVAudioSession.Mode, options _: AVAudioSession.CategoryOptions) throws {}
    func setActive(_ active: Bool, options _: AVAudioSession.SetActiveOptions) throws {}
}

/// Goes on however often it is cancelled.
private nonisolated final class StuckTask: URLSessionDataTask, @unchecked Sendable {
    private struct Steps {
        var isStuck = true
        var cancels = 0
        var endsAfterSecondCancel = false
        var looks = 0
    }

    private let steps = OSAllocatedUnfairLock(initialState: Steps())
    var isCancelled: Bool { self.steps.withLock { $0.cancels > 0 } }
    var isStuck: Bool {
        get { self.steps.withLock { $0.isStuck } }
        set { self.steps.withLock { $0.isStuck = newValue } }
    }
    /// It then ends at the fifth look after the second cancel. No clock is needed for that.
    var endsAfterSecondCancel: Bool {
        get { self.steps.withLock { $0.endsAfterSecondCancel } }
        set { self.steps.withLock { $0.endsAfterSecondCancel = newValue } }
    }
    override var state: URLSessionTask.State {
        self.steps.withLock { steps in
            if steps.endsAfterSecondCancel, steps.cancels > 1 {
                steps.looks += 1
                if steps.looks >= 5 { steps.isStuck = false }
            }
            return steps.isStuck ? .running : .completed
        }
    }
    override func resume() {}
    override func cancel() { self.steps.withLock { $0.cancels += 1 } }
}
