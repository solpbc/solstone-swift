// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import XCTest

final class SafariSourceStatusTests: XCTestCase {
    private func isolatedDefaults(_ name: String) -> UserDefaults {
        let suite = "SafariSourceStatusTests.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        self.addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func snapshot(contact: Bool = true, full: Bool = false, confirmed: Bool = true, accepted: Bool = true) -> SafariBrowserSnapshot {
        SafariBrowserSnapshot(confirmed: confirmed, heldBytes: 0, queuedBytes: 0, lastAccepted: accepted ? Date() : nil,
            lastContact: contact ? Date() : nil, full: full)
    }

    @MainActor
    func testWaitingCountsSafariOnceAcrossAdoptionAndReadFailureStaysUnknown() {
        let first = UUID(), second = UUID()
        var local: SafariBrowserSnapshot? = self.snapshot()
        local?.pendingPeriodIDs = [first, second]
        let source = SafariSourceModel(load: {
            guard let local else { throw SafariBrowserError.storage }
            return local
        }, defaults: self.isolatedDefaults("waiting"))
        let mirror = TransferStatusMirror()
        source.bindTransferMirror(mirror)
        XCTAssertEqual(source.waitingCount, 2)
        var browser = TransferSourceStatusSnapshot(queuedCount: 1, attentionCount: 0, inFlightCount: 0,
            deliveredCount: 0, droppedCount: 0, lastDeliveredAt: nil, lastErrorDetail: nil,
            recentErrorCount: 0, bytesPerSecond: 0)
        var transfer = TransferStatusSnapshot(counters: .empty, paused: false, policyPaused: false,
            backoffPendingCount: 0, soonestNextAttemptAt: nil, endpointHeld: false,
            lastEventSummary: nil, lastUpdatedAt: Date(), sources: ["browser": browser],
            aggregateBytesPerSecond: 0, heldItemIDs: [first])
        mirror.apply(snapshot: transfer)
        XCTAssertEqual(source.waitingCount, 2)
        local?.pendingPeriodIDs = []
        source.refresh()
        XCTAssertEqual(source.waitingCount, 1)
        browser.queuedCount = 0
        browser.attentionCount = 2
        transfer.sources = ["browser": browser]
        transfer.heldItemIDs = []
        mirror.apply(snapshot: transfer)
        XCTAssertEqual(source.waitingCount, 0, "attention items must not inflate Safari waitingCount")
        XCTAssertEqual(source.failedCount, 2)
        XCTAssertTrue(source.waitingIsKnown)
        local = nil
        source.refresh()
        XCTAssertFalse(source.waitingIsKnown)
        for state in [HomeStatusPillState.caughtUp, .syncing, .waiting] {
            let lead = StatusPaneLead.resolve(pillState: state, waitingTotal: 0,
                showsConnectionDetails: true, quiet: WaitingSnapshot(safariKnown: source.waitingIsKnown).quiet)
            XCTAssertEqual(lead.lead, .headline(SourceVocabulary.connectedLabel))
            XCTAssertNil(lead.subline)
        }
        local = self.snapshot()
        source.refresh()
        XCTAssertTrue(source.waitingIsKnown)
    }

    func testUnreadableSafariKeepsPositiveMinimumInEveryConnectionState() {
        let states: [HomeStatusPillState] = [.caughtUp, .syncing, .waiting, .connecting,
            .offline, .notPaired, .stalled, .refused, .awaitingMarkConfirmation]
        for state in states {
            for knownWaiting in [0, 2] {
                let presentation = StatusPaneLead.resolve(pillState: state, waitingTotal: knownWaiting,
                    showsConnectionDetails: true, quiet: .holding)
                if case .count(let count, _, _) = presentation.lead {
                    XCTAssertEqual(count, knownWaiting)
                    XCTAssertGreaterThan(count, 0)
                } else {
                    XCTAssertEqual(knownWaiting, 0)
                    XCTAssertNotEqual(presentation.headline, SourceVocabulary.syncedHeadline)
                }
            }
        }
    }

    func testFreshLocationUsesEnrollmentButDeniedSetupKeepsRecovery() {
        XCTAssertTrue(locationShowsEnrollment(state: .readyToSetUp, hasAttention: false))
        XCTAssertTrue(locationShowsEnrollment(state: .off, hasAttention: false))
        XCTAssertFalse(locationShowsEnrollment(state: .readyToSetUp, hasAttention: true))
        for state in [SourceState.active, .paused, .needsAttention, .enrolling] {
            XCTAssertFalse(locationShowsEnrollment(state: state, hasAttention: false))
        }
    }

    func testTheSourceIsReadyToSetUpUntilSafarisExtensionAnswers() {
        XCTAssertEqual(SafariSourceStatus(snapshot: self.snapshot(contact: false)).sourceState, .readyToSetUp)
        XCTAssertEqual(SafariSourceStatus(snapshot: self.snapshot()).sourceState, .active)
    }

    func testSetUpLastsUntilTheFirstPageComesIn() {
        let waiting = self.snapshot(accepted: false)
        XCTAssertEqual(SafariSourceStatus(snapshot: waiting).sourceState, .readyToSetUp)
        XCTAssertTrue(SafariSetUpStep.isShown(snapshot: waiting))
        XCTAssertFalse(SafariSetUpStep.isShown(snapshot: self.snapshot()))
        XCTAssertFalse(SafariSetUpStep.isShown(snapshot: self.snapshot(full: true, accepted: false)))
    }

    func testTheSwitchOrTheExtensionsHelloMovesSetUpOn() {
        let silent = self.snapshot(contact: false, accepted: false)
        XCTAssertEqual(SafariSetUpStep(snapshot: silent, extensionOn: nil), .turnOn)
        XCTAssertEqual(SafariSetUpStep(snapshot: silent, extensionOn: false), .turnOn)
        XCTAssertEqual(SafariSetUpStep(snapshot: silent, extensionOn: true), .addSite)
        XCTAssertEqual(SafariSetUpStep(snapshot: self.snapshot(accepted: false), extensionOn: nil), .addSite)
        XCTAssertEqual(SafariSetUpStep(snapshot: self.snapshot(accepted: false), extensionOn: false), .turnOn)
    }

    func testTheFirstSiteIsReadAsABareHost() {
        XCTAssertEqual(SafariFirstSite.host(from: " NYTimes.com "), "nytimes.com")
        XCTAssertEqual(SafariFirstSite.host(from: "https://www.nytimes.com/section?x=1"), "www.nytimes.com")
        XCTAssertNil(SafariFirstSite.host(from: "nytimes"))
        XCTAssertNil(SafariFirstSite.host(from: "not a site.com"))
        XCTAssertEqual(SafariFirstSite.urls(for: "nytimes.com").map(\.absoluteString),
                       ["x-safari-https://nytimes.com", "https://nytimes.com"])
    }

    func testTurningTheExtensionOffInSettingsShowsAsOff() {
        let off = safariSourceModel(snapshot: self.snapshot(), extensionOn: false, isJournalPaired: true)
        XCTAssertEqual(off.state, .off)
        XCTAssertEqual(off.subtext, SafariVocabulary.extensionOff)
        XCTAssertEqual(SafariSourceStatus(snapshot: self.snapshot(), extensionOn: true).sourceState, .active)
        XCTAssertEqual(SafariSourceStatus(snapshot: self.snapshot(), extensionOn: nil).sourceState, .active)
    }

    func testAFullStoreShowsAsItsOwnState() {
        let full = SafariSourceStatus(snapshot: self.snapshot(full: true))
        XCTAssertEqual(full.sourceState, .needsAttention)
        XCTAssertEqual(full.attention, SafariVocabulary.full)
        XCTAssertEqual(SafariSourceStatus(snapshot: nil).sourceState, .needsAttention)
    }

    func testWithoutAConfirmedJournalTheSourceIsOffAndSaysWhy() {
        let awaiting = safariSourceModel(snapshot: self.snapshot(confirmed: false), isJournalPaired: true)
        XCTAssertEqual(awaiting.state, .off)
        XCTAssertEqual(awaiting.subtext, SafariVocabulary.awaitingMark)
        let unpaired = safariSourceModel(snapshot: self.snapshot(confirmed: false), isJournalPaired: false)
        XCTAssertEqual(unpaired.subtext, SafariVocabulary.notPaired)
    }

    // MARK: - Phase 1 Startup & Foreground Unblock Tests

    @MainActor
    func testDeferredInitialLoadStartsCheckingThenTransitionsAndPreservesOrderingAndCustomLoad() async {
        // 1. deferInitialLoad == true starts with hasLoaded == false, .checking, waitingIsKnown == false.
        let activeSnap = self.snapshot()
        let deferred = SafariSourceModel(
            loadAsync: { activeSnap },
            defaults: self.isolatedDefaults("deferred"),
            deferInitialLoad: true
        )
        XCTAssertFalse(deferred.hasLoaded)
        XCTAssertNil(deferred.snapshot)
        XCTAssertFalse(deferred.waitingIsKnown)
        let checkingStatus = SafariSourceStatus(snapshot: deferred.snapshot, extensionOn: nil, hasLoaded: deferred.hasLoaded)
        XCTAssertEqual(checkingStatus.sourceState, .checking)
        XCTAssertNil(checkingStatus.attention)
        let checkingModel = safariSourceModel(snapshot: deferred.snapshot, extensionOn: nil, isJournalPaired: true, hasLoaded: deferred.hasLoaded)
        XCTAssertEqual(checkingModel.state, .checking)
        XCTAssertNil(checkingModel.attention)

        // Transitions cleanly to .active after refreshAsync().
        await deferred.refreshAsync()
        XCTAssertTrue(deferred.hasLoaded)
        XCTAssertTrue(deferred.waitingIsKnown)
        XCTAssertEqual(
            SafariSourceStatus(snapshot: deferred.snapshot, extensionOn: nil, hasLoaded: deferred.hasLoaded).sourceState,
            .active
        )

        // Read failure after load transitions to .needsAttention / unreadable.
        let failing = SafariSourceModel(
            loadAsync: { throw SafariBrowserError.storage },
            defaults: self.isolatedDefaults("failing"),
            deferInitialLoad: true
        )
        await failing.refreshAsync()
        XCTAssertTrue(failing.hasLoaded)
        XCTAssertNil(failing.snapshot)
        let failedStatus = SafariSourceStatus(snapshot: failing.snapshot, extensionOn: nil, hasLoaded: failing.hasLoaded)
        XCTAssertEqual(failedStatus.sourceState, .needsAttention)
        XCTAssertEqual(failedStatus.attention, SafariVocabulary.unreadable)

        // 2. Default off-main runner executes off @MainActor.
        let ranOffMain = SafariStatusFlag()
        let offMainSnap = await SafariSourceModel.loadSnapshotOffMain {
            ranOffMain.set(!Thread.isMainThread)
            return SafariBrowserSnapshot(confirmed: true, heldBytes: 0, queuedBytes: 0, lastAccepted: Date(), lastContact: Date(), full: false)
        }
        XCTAssertNotNil(try? offMainSnap.get())
        XCTAssertTrue(ranOffMain.get())
        XCTAssertTrue(Thread.isMainThread)

        // 3. Generation ordering: slow earlier refreshAsync() cannot overwrite newer refreshAsync() or refresh().
        let slowStarted = DispatchSemaphore(value: 0)
        let slowRelease = DispatchSemaphore(value: 0)
        let callIndex = SafariStatusCounter()
        let olderSnap = self.snapshot(confirmed: false)
        let newerSnap = self.snapshot(confirmed: true)
        let ordered = SafariSourceModel(
            load: { newerSnap },
            loadAsync: {
                let n = callIndex.next()
                if n == 1 {
                    slowStarted.signal()
                    await TestSemaphore.wait(slowRelease)
                    return olderSnap
                }
                return newerSnap
            },
            defaults: self.isolatedDefaults("ordered"),
            deferInitialLoad: true
        )
        let slowTask = Task { await ordered.refreshAsync() }
        let slowResult = await TestSemaphore.wait(slowStarted, timeout: .now() + 5)
        XCTAssertEqual(slowResult, .success)
        await ordered.refreshAsync()
        XCTAssertEqual(ordered.snapshot, newerSnap)
        slowRelease.signal()
        await slowTask.value
        XCTAssertEqual(ordered.snapshot, newerSnap, "stale refreshAsync() must not overwrite newer refreshAsync()")

        // Stale refreshAsync() cannot overwrite newer sync refresh() either.
        let slow2Started = DispatchSemaphore(value: 0)
        let slow2Release = DispatchSemaphore(value: 0)
        let syncSnap = self.snapshot(full: true)
        let syncBeatsAsync = SafariSourceModel(
            load: { syncSnap },
            loadAsync: {
                slow2Started.signal()
                await TestSemaphore.wait(slow2Release)
                return olderSnap
            },
            defaults: self.isolatedDefaults("syncBeats"),
            deferInitialLoad: true
        )
        let slow2Task = Task { await syncBeatsAsync.refreshAsync() }
        let slow2Result = await TestSemaphore.wait(slow2Started, timeout: .now() + 5)
        XCTAssertEqual(slow2Result, .success)
        syncBeatsAsync.refresh()
        XCTAssertEqual(syncBeatsAsync.snapshot, syncSnap)
        slow2Release.signal()
        await slow2Task.value
        XCTAssertEqual(syncBeatsAsync.snapshot, syncSnap, "stale refreshAsync() must not overwrite newer sync refresh()")

        // 4. Custom sync `load` closure (e.g. SafariUITestSource.seeded()) is honored by refreshAsync().
        let seededSnap = self.snapshot(full: true)
        var customLoadCalls = 0
        let seeded = SafariSourceModel(load: {
            customLoadCalls += 1
            return seededSnap
        }, defaults: self.isolatedDefaults("seeded"))
        XCTAssertEqual(customLoadCalls, 1)
        await seeded.refreshAsync()
        XCTAssertEqual(customLoadCalls, 2)
        XCTAssertEqual(seeded.snapshot, seededSnap)
    }

    @MainActor
    func testUnenrolledSafariStaysReadyToSetUpWhileDiagnosticsKeepErrorAndRealEmptyStoreDoesNotPoison() async throws {
        let defaults = self.isolatedDefaults("unenrolled")

        // Negative twin against real SafariBrowserStore: creating an empty inbox.sqlite on launch #1
        // with no extension contact must NOT flip everSetUp to true.
        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("safari-empty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let realStoreModel = SafariSourceModel(
            loadAsync: { try SafariBrowserStore(root: storeRoot).snapshot() },
            readExtensionOn: { false },
            defaults: defaults,
            deferInitialLoad: true
        )
        XCTAssertFalse(realStoreModel.everSetUp)
        XCTAssertEqual(
            SafariSourceStatus(snapshot: realStoreModel.snapshot, extensionOn: realStoreModel.extensionOn, hasLoaded: realStoreModel.hasLoaded, everSetUp: realStoreModel.everSetUp).sourceState,
            .readyToSetUp
        )
        XCTAssertTrue(SafariSetUpStep.isShown(snapshot: realStoreModel.snapshot, everSetUp: realStoreModel.everSetUp))
        await realStoreModel.refreshAsync()
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeRoot.appendingPathComponent(SafariBrowserStore.databaseFilename).path))
        XCTAssertFalse(realStoreModel.everSetUp, "empty inbox.sqlite created on launch must not poison everSetUp")

        // Read failure when never set up stays .readyToSetUp on Home/Detail while preserving diagnosticLines.
        let failingFresh = SafariSourceModel(
            loadAsync: { throw SafariBrowserError.storage },
            readExtensionOn: { false },
            defaults: defaults,
            deferInitialLoad: true
        )
        await failingFresh.refreshAsync()
        XCTAssertTrue(failingFresh.hasLoaded)
        XCTAssertNil(failingFresh.snapshot)
        XCTAssertFalse(failingFresh.everSetUp)
        XCTAssertEqual(
            SafariSourceStatus(snapshot: failingFresh.snapshot, extensionOn: failingFresh.extensionOn, hasLoaded: failingFresh.hasLoaded, everSetUp: failingFresh.everSetUp).sourceState,
            .readyToSetUp
        )
        XCTAssertFalse(failingFresh.diagnosticLines.isEmpty)

        // If extensionOn == true even with everSetUp == false, unreadable store escalates to .needsAttention.
        XCTAssertEqual(
            SafariSourceStatus(snapshot: nil, extensionOn: true, hasLoaded: true, everSetUp: false).sourceState,
            .needsAttention
        )

        // Upgrade path: existing sawWorking flag marks everSetUp == true immediately.
        let upgradeDefaults = self.isolatedDefaults("upgrade")
        upgradeDefaults.set(true, forKey: SafariSourceModel.sawWorkingKey)
        let upgraded = SafariSourceModel(
            loadAsync: { throw SafariBrowserError.storage },
            defaults: upgradeDefaults,
            deferInitialLoad: true
        )
        XCTAssertTrue(upgraded.everSetUp)
        XCTAssertEqual(
            SafariSourceStatus(snapshot: upgraded.snapshot, extensionOn: nil, hasLoaded: upgraded.hasLoaded, everSetUp: upgraded.everSetUp).sourceState,
            .checking
        )
        await upgraded.refreshAsync()
        XCTAssertEqual(
            SafariSourceStatus(snapshot: upgraded.snapshot, extensionOn: nil, hasLoaded: upgraded.hasLoaded, everSetUp: upgraded.everSetUp).sourceState,
            .needsAttention
        )
        XCTAssertFalse(SafariSetUpStep.isShown(snapshot: upgraded.snapshot, everSetUp: upgraded.everSetUp))
    }

    @MainActor
    func testRetryFullInboxDrainsBeforeRefreshAndBrowserAttentionRetryAndDiscardWorkOnSettledRefusals() async throws {
        let defaults = self.isolatedDefaults("full")

        let state = SafariFullRetryBox()
        let model = SafariSourceModel(
            loadAsync: {
                state.record("load")
                return SafariBrowserSnapshot(
                    confirmed: true,
                    heldBytes: state.isFull ? 64 * 1024 * 1024 : 0,
                    queuedBytes: 0,
                    lastAccepted: Date(),
                    lastContact: Date(),
                    full: state.isFull
                )
            },
            defaults: defaults,
            drainHandler: {
                state.record("drain")
                state.clearFull()
                return true
            },
            deferInitialLoad: true
        )
        await model.refreshAsync()
        XCTAssertEqual(model.snapshot?.full, true)

        await model.retryFullInbox()
        XCTAssertEqual(model.snapshot?.full, false)
        XCTAssertEqual(state.events, ["load", "drain", "load"])

        // Delivery presentation never claims nothingWaiting or noPageYet while browserAttentionCount > 0
        // or when the shared store snapshot could not be read.
        let attentionNoSnapshot = SafariDeliveryPresentation(
            heldBytes: 0,
            queuedBytes: 0,
            browserAttentionCount: 1,
            hasSnapshot: false,
            hasLastAccepted: false
        )
        XCTAssertEqual(attentionNoSnapshot.mode, .attention)
        XCTAssertFalse(attentionNoSnapshot.showsNoPageYet)
        let attentionWithSnapshot = SafariDeliveryPresentation(
            heldBytes: 0,
            queuedBytes: 0,
            browserAttentionCount: 1,
            hasSnapshot: true,
            hasLastAccepted: false
        )
        XCTAssertEqual(attentionWithSnapshot.mode, .attention)
        XCTAssertFalse(attentionWithSnapshot.showsNoPageYet)
        XCTAssertEqual(
            SafariDeliveryPresentation(heldBytes: 128, queuedBytes: 0, browserAttentionCount: 0).mode,
            .waiting
        )
        let calmEmpty = SafariDeliveryPresentation(
            heldBytes: 0,
            queuedBytes: 0,
            browserAttentionCount: 0,
            hasSnapshot: true,
            hasLastAccepted: false
        )
        XCTAssertEqual(calmEmpty.mode, .nothingWaiting)
        XCTAssertTrue(calmEmpty.showsNoPageYet)

        // Real TransferEngine test: manual retryBrowserAttention retries a settled 400 browser refusal
        // (which automatic retryAttention(source:) skips), and discardBrowserAttention drops permanent attention.
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }
        let failBrowser = OSAllocatedUnfairLock(initialState: true)
        TransferURLProtocol.handler = { request, body in
            if failBrowser.withLock({ $0 }) {
                return (transferTestResponse(for: request, statusCode: 400), Data(#"{"error":"invalid"}"#.utf8))
            }
            return (
                transferTestResponse(for: request, statusCode: 200),
                transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
            )
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("safari-attention-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let harness = makeTransferCutoverHarness(
            rootURL: tempRoot.appendingPathComponent("Transfers", isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: TransferEndpointResolverStub(
                .available(TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!))
            ),
            maxConcurrent: 1
        )
        try await harness.engine.start()
        model.bindTransferMirror(harness.mirror)
        model.bindTransferEngine(harness.engine)

        func enqueueBrowserItem(id: UUID) async throws {
            let payload = Data(#"{"type":"page"}\n"#.utf8)
            let start = Date(timeIntervalSince1970: 1_796_000_000)
            let manifest = TransferManifest(
                itemID: id,
                source: "browser",
                createdAt: start,
                priority: TransferPriorityInputs(basePriority: .low, sourceKey: "browser"),
                payloadParts: [
                    TransferPayloadPartDescriptor(
                        partID: "browser",
                        kind: .file,
                        relativePath: "browser_pages.jsonl",
                        filename: "browser_pages.jsonl",
                        contentType: "application/x-ndjson",
                        byteCount: payload.count,
                        contentHash: nil
                    ),
                ],
                endpoint: TransferEndpointDescriptor(
                    destinationKind: .observerIngest,
                    path: "/app/devices/ingest"
                ),
                observerIngest: TransferObserverIngestMetadata(
                    platform: "ios",
                    segment: "000000_60",
                    day: "20261213",
                    startedAt: start,
                    durationS: 60,
                    sources: ["browser"],
                    ingestProtocolVersion: 3,
                    tz: "UTC",
                    utcOffsetSeconds: 0
                )
            )
            _ = try await harness.engine.enqueue(manifest: manifest, payloads: ["browser": payload])
        }

        try await enqueueBrowserItem(id: UUID())
        try await transferTestWaitFor("browser item enters attention on 400") {
            await MainActor.run { model.browserAttentionCount == 1 }
        }

        failBrowser.withLock { $0 = false }
        await model.retryBrowserAttention()
        try await transferTestWaitFor("retryBrowserAttention delivers settled refusal") {
            let delivered = await harness.engine.snapshot().counters.deliveredCount
            let attention = await MainActor.run { model.browserAttentionCount }
            return delivered == 1 && attention == 0
        }

        failBrowser.withLock { $0 = true }
        try await enqueueBrowserItem(id: UUID())
        try await transferTestWaitFor("second browser item enters attention") {
            await MainActor.run { model.browserAttentionCount == 1 }
        }
        // Even if the SQLite snapshot still carries stale queuedBytes from before discard,
        // liveQueuedBytesForDisplay uses the live transfer mirror so discarding attention
        // transitions directly to .nothingWaiting instead of flashing .waiting.
        let staleQueuedModel = SafariSourceModel(
            loadAsync: {
                state.record("stale-load")
                return SafariBrowserSnapshot(
                    confirmed: true,
                    heldBytes: 0,
                    queuedBytes: 4096,
                    lastAccepted: Date(),
                    lastContact: Date(),
                    full: false
                )
            },
            defaults: self.isolatedDefaults("stale-queued"),
            drainHandler: {
                state.record("stale-drain")
                return true
            },
            deferInitialLoad: true
        )
        await staleQueuedModel.refreshAsync()
        staleQueuedModel.bindTransferMirror(harness.mirror)
        staleQueuedModel.bindTransferEngine(harness.engine)
        XCTAssertEqual(staleQueuedModel.snapshot?.queuedBytes, 4096)
        XCTAssertEqual(
            SafariDeliveryPresentation(
                heldBytes: staleQueuedModel.snapshot?.heldBytes ?? 0,
                queuedBytes: staleQueuedModel.liveQueuedBytesForDisplay,
                browserAttentionCount: staleQueuedModel.browserAttentionCount
            ).mode,
            .attention
        )
        let confirmed = await staleQueuedModel.browserAttentionIDs()
        await staleQueuedModel.discardBrowserAttention(confirmed)
        try await transferTestWaitFor("discardBrowserAttention drops browser attention") {
            let dropped = await harness.engine.snapshot().counters.droppedCount
            let attention = await MainActor.run { staleQueuedModel.browserAttentionCount }
            return dropped == 1 && attention == 0
        }
        XCTAssertEqual(staleQueuedModel.liveQueuedBytesForDisplay, 0)
        XCTAssertEqual(
            SafariDeliveryPresentation(
                heldBytes: staleQueuedModel.snapshot?.heldBytes ?? 0,
                queuedBytes: staleQueuedModel.liveQueuedBytesForDisplay,
                browserAttentionCount: staleQueuedModel.browserAttentionCount
            ).mode,
            .nothingWaiting
        )
        XCTAssertEqual(state.events.suffix(2), ["stale-drain", "stale-load"])
        await harness.engine.pause()
    }

    func testSafariSourceDetailPollsOnlyWhileActiveWithoutDuplicateForegroundRefresh() throws {
        let root = StringLiteralGrepSupport.worktreeRoot()
        let viewText = try String(
            contentsOf: root.appendingPathComponent("Sources/SafariSource/SafariSourceDetailView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(viewText.contains(".task(id: self.scenePhase == .active) {"))
        XCTAssertTrue(viewText.contains("guard self.scenePhase == .active else { return }"))
        let onChangeStart = try XCTUnwrap(viewText.range(of: ".onChange(of: self.scenePhase)"))
        let onDisappearStart = try XCTUnwrap(viewText[onChangeStart.lowerBound...].range(of: ".onDisappear"))
        let onChangeSlice = viewText[onChangeStart.lowerBound..<onDisappearStart.lowerBound]
        XCTAssertFalse(
            onChangeSlice.contains("refreshAsync()"),
            "foreground return must rely on .task(id: self.scenePhase == .active) instead of spawning a duplicate refreshAsync()"
        )
        XCTAssertTrue(onChangeSlice.contains("refreshExtensionState()"))
    }
}

private nonisolated final class SafariFullRetryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _isFull = true
    private var _events: [String] = []
    var isFull: Bool { self.lock.withLock { self._isFull } }
    var events: [String] { self.lock.withLock { self._events } }
    func clearFull() { self.lock.withLock { self._isFull = false } }
    func record(_ event: String) { self.lock.withLock { self._events.append(event) } }
}

private nonisolated final class SafariStatusCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { self.lock.lock(); defer { self.lock.unlock() }; self.count += 1; return self.count }
}

private nonisolated final class SafariStatusFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func get() -> Bool { self.lock.lock(); defer { self.lock.unlock() }; return self.value }
    func set(_ newValue: Bool) { self.lock.lock(); self.value = newValue; self.lock.unlock() }
}
