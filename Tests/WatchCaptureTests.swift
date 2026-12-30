// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import Foundation
import os
import XCTest

@MainActor
final class WatchCaptureTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchCaptureTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        super.tearDown()
    }

    private func catalogEntries(for storage: WatchCaptureTestStorage) async -> [WatchCaptureCatalogEntry] {
        await WatchCaptureStorageActor(
            paths: storage.paths,
            fileWriter: storage.fileWriter
        ).scanCatalog(transactionClass: .maintenance).entries
    }

    func testRolloverKeepsAudioSessionActiveUntilOwnerStop() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })

        XCTAssertEqual(harness.recorder.startURLs.count, 2)
        XCTAssertFalse(harness.audioSession.setActiveCalls.contains(false))

        harness.engine.stop(); await harness.engine.settled()

        XCTAssertEqual(harness.audioSession.setActiveCalls, [true, false])
    }

    func testClockRolloverFinalizesCurrentSegmentAndOpensNext() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.clock.advance(by: 300)
        await self.drain(until: {
            let manifests = await self.catalogEntries(for: harness.storage).map(\.manifest)
            return harness.recorder.startURLs.count == 2
                && manifests.contains { $0.state == .queued }
                && manifests.contains { $0.state == .persisted }
        })

        let manifests = await self.catalogEntries(for: harness.storage).map(\.manifest)
        XCTAssertEqual(harness.recorder.startURLs.count, 2)
        XCTAssertTrue(manifests.contains { $0.state == .queued })
        XCTAssertTrue(manifests.contains { $0.state == .persisted })
    }

    func testStatusHeartbeatPublishesIncreasingSequenceWhileStationary() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } && self.pendingSleeperCount(in: harness.clock) >= 2 })
        let initial = try XCTUnwrap(statuses.last)
        harness.clock.advance(by: 15)
        await self.drain(until: { statuses.count >= 2 && statuses.last?.seq == initial.seq + 1 })

        let heartbeat = try XCTUnwrap(statuses.last)
        XCTAssertEqual(initial.phase, .observing)
        XCTAssertEqual(heartbeat.phase, .observing)
        XCTAssertEqual(heartbeat.seq, initial.seq + 1)
        XCTAssertEqual(heartbeat.sessionID, initial.sessionID)
        XCTAssertEqual(heartbeat.startedAt, initial.startedAt)
    }

    func testHeartbeatPublishOmitsDiagnosticsEnvelopeWhileIncrementingSequence() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        var refreshCount = 0
        var envelopeReads = 0
        let cached = Data("cached-envelope".utf8)
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }
        harness.engine.onDiagnosticsRefreshRequested = {
            refreshCount += 1
        }
        harness.engine.onDiagnosticsEnvelopeRequested = { _ in
            envelopeReads += 1
            return cached
        }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } && self.pendingSleeperCount(in: harness.clock) >= 2 })
        let initial = try XCTUnwrap(statuses.last)
        XCTAssertEqual(initial.diagnosticsEnvelope, cached)
        let refreshesAfterStart = refreshCount
        let readsAfterStart = envelopeReads
        harness.clock.advance(by: 15)
        await self.drain(until: { statuses.count >= 2 && statuses.last?.seq == initial.seq + 1 })

        XCTAssertEqual(refreshCount, refreshesAfterStart)
        XCTAssertEqual(envelopeReads, readsAfterStart)
        XCTAssertNil(statuses.last?.diagnosticsEnvelope)
        XCTAssertEqual(statuses.last?.phase, .observing)
        XCTAssertEqual(statuses.last?.seq, initial.seq + 1)
    }

    func testCaptureLifecycleDoesNotAwaitDiagnosticsRefreshWork() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        let diagnosticsGate = WatchCaptureHoldGate()
        var diagnosticsTask: Task<Void, Never>?
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }
        harness.engine.onDiagnosticsRefreshRequested = {
            guard diagnosticsTask == nil else { return }
            diagnosticsTask = Task {
                await diagnosticsGate.suspend()
            }
        }

        harness.engine.start()
        await harness.engine.settled()
        await self.waitForGate(diagnosticsGate)
        XCTAssertEqual(harness.engine.ownerPresentation.status, .active)
        XCTAssertEqual(statuses.last?.phase, .observing)

        harness.engine.stop()
        await harness.engine.settled()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
        XCTAssertEqual(statuses.suffix(2).map(\.phase), [.stopping, .idle])

        await diagnosticsGate.open()
        await diagnosticsTask?.value
    }

    func testRepublishCurrentStatusEmitsCurrentPhaseImmediately() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } && self.pendingSleeperCount(in: harness.clock) >= 2 })
        let initial = try XCTUnwrap(statuses.last)
        statuses.removeAll()
        harness.clock.advance(by: 1)
        let republishAt = harness.clock.now()

        await harness.engine.republishCurrentStatus()

        let republished = try XCTUnwrap(statuses.last)
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(republished.phase, .observing)
        XCTAssertEqual(republished.asOf, republishAt)
        XCTAssertEqual(republished.seq, initial.seq + 1)
        XCTAssertEqual(republished.sessionID, initial.sessionID)
        XCTAssertEqual(republished.startedAt, initial.startedAt)
    }

    func testRefreshRelayCountsFromDiskPublishesOnceWhenQueuedAndTransferringCountsChange() async throws {
        let harness = try self.makeHarness()
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .queued,
            sensors: [.audio]
        )
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt.addingTimeInterval(60),
            state: .transferring,
            sensors: [.audio]
        )

        await harness.engine.refreshRelayCountsFromDisk()

        let published = try XCTUnwrap(statuses.last)
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(published.phase, .idle)
        XCTAssertEqual(published.queuedCount, 1)
        XCTAssertEqual(published.transferringCount, 1)

        statuses.removeAll()
        await harness.engine.refreshRelayCountsFromDisk()

        XCTAssertTrue(statuses.isEmpty)
    }

    func testPartialRelayCountRefreshCannotLowerPreviouslyVerifiedCounts() async throws {
        let harness = try self.makeHarness()
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        let firstDirectory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .queued,
            sensors: [.audio]
        )
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt.addingTimeInterval(60),
            state: .queued,
            sensors: [.audio]
        )
        await harness.engine.refreshRelayCountsFromDisk()
        XCTAssertEqual(harness.engine.ownerPresentation.queuedCount, 2)

        try FileManager.default.removeItem(at: firstDirectory)
        let malformedDay = harness.storage.rootURL.appendingPathComponent("malformed-day")
        try Data("not a directory".utf8).write(to: malformedDay, options: .atomic)

        await harness.engine.refreshRelayCountsFromDisk()

        XCTAssertEqual(harness.engine.ownerPresentation.queuedCount, 2)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .manifestCatalogPartial)

        try FileManager.default.removeItem(at: malformedDay)
        await harness.engine.refreshRelayCountsFromDisk()

        XCTAssertEqual(harness.engine.ownerPresentation.queuedCount, 1)
        XCTAssertNil(harness.engine.ownerPresentation.persistenceAdvisory)
    }

    func testPartialRelayCountRefreshDoesNotDoubleCountStateTransitions() async throws {
        let harness = try self.makeHarness()
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .queued,
            sensors: [.audio]
        )
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt.addingTimeInterval(60),
            state: .queued,
            sensors: [.audio]
        )
        await harness.engine.refreshRelayCountsFromDisk()

        let queuedCatalog = await harness.storageActor.scanCatalog(transactionClass: .maintenance)
        for entry in queuedCatalog.entries where entry.manifest.state == .queued {
            var transferring = entry.manifest
            transferring.state = .transferring
            try await harness.storageActor.writeManifest(
                transferring,
                entry: entry,
                ensuringDirectory: false,
                transactionClass: .captureSafety
            )
        }
        try Data("not a directory".utf8).write(
            to: harness.storage.rootURL.appendingPathComponent("malformed-day"),
            options: .atomic
        )

        await harness.engine.refreshRelayCountsFromDisk()

        let presentation = harness.engine.ownerPresentation
        XCTAssertEqual(presentation.queuedCount, 2)
        XCTAssertEqual(presentation.transferringCount, 0)
        XCTAssertEqual(presentation.queuedCount + presentation.transferringCount, 2)
        XCTAssertEqual(presentation.persistenceAdvisory, .manifestCatalogPartial)
    }

    func testDeliveredSegmentsCountAsConfirmingAndTerminalStatesAsHandedOff() async throws {
        let harness = try self.makeHarness()
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .delivered,
            sensors: [.audio]
        )
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt.addingTimeInterval(60),
            state: .acked,
            sensors: [.audio]
        )
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt.addingTimeInterval(120),
            state: .safeToDelete,
            sensors: [.audio]
        )

        await harness.engine.refreshRelayCountsFromDisk()

        XCTAssertEqual(harness.engine.ownerPresentation.confirmingCount, 1)
        XCTAssertEqual(harness.engine.ownerPresentation.handedOffCount, 2)
    }

    func testStartStopPublishObservingStoppingAndIdle() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } })
        harness.engine.stop(); await harness.engine.settled()

        XCTAssertEqual(statuses.first?.phase, .observing)
        XCTAssertEqual(statuses.suffix(2).map(\.phase), [.stopping, .idle])
        XCTAssertNotNil(statuses.last?.sessionID)
        XCTAssertNotNil(statuses.last?.startedAt)
        XCTAssertEqual(statuses.last?.audioTerminalReason, .ownerStopped)
        XCTAssertEqual(statuses.last?.audioTerminalDisposition, .ownerStopped)
    }

    func testRolloverPublishesObservingForContinuedSession() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        statuses.removeAll()
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 && statuses.contains { $0.phase == .observing } })
        await harness.engine.settled()

        XCTAssertEqual(statuses.last?.phase, .observing)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
    }

    func testInterruptionFinalizesCapturedAudioAndEndedResumesSameEnabledSession() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } })
        statuses.removeAll()
        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await self.drain(until: { statuses.last?.phase == .idle })
        await harness.engine.settled()

        let interruptedRecordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let interruptedRecord = try XCTUnwrap(interruptedRecordValue)
        XCTAssertEqual(statuses.last?.phase, .idle)
        XCTAssertNil(statuses.last?.audioTerminalReason)
        XCTAssertNil(statuses.last?.audioTerminalDisposition)
        XCTAssertEqual(interruptedRecord.state, .active)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        let interruptedManifestStates = await self.catalogEntries(for: harness.storage).map(\.manifest.state)
        XCTAssertEqual(interruptedManifestStates, [.queued])

        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
            ]
        )
        await self.drain(until: { harness.recorder.startURLs.count == 2 && statuses.last?.phase == .observing })
        await harness.engine.settled()

        let resumedRecordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let resumedRecord = try XCTUnwrap(resumedRecordValue)
        XCTAssertEqual(resumedRecord.sessionID, interruptedRecord.sessionID)
        XCTAssertEqual(resumedRecord.state, .active)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.engine.ownerPresentation.status, .active)
        XCTAssertNil(harness.engine.ownerPresentation.terminalReason)
    }

    func testReconcileOnLaunchPublishesInitialBacklogOnce() async throws {
        let harness = try self.makeHarness()
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .queued,
            sensors: [.audio]
        )
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt.addingTimeInterval(60),
            state: .transferring,
            sensors: [.audio]
        )

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let published = try XCTUnwrap(statuses.last)
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(published.phase, .idle)
        XCTAssertEqual(published.queuedCount, 1)
        XCTAssertEqual(published.transferringCount, 1)
    }

    func testReconcileOnLaunchPublishesInitialBacklogFromFinalizedManifests() async throws {
        let harness = try self.makeHarness()
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .finalized,
            sensors: [.audio]
        )
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt.addingTimeInterval(60),
            state: .finalized,
            sensors: [.audio]
        )
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt.addingTimeInterval(120),
            state: .transferring,
            sensors: [.audio]
        )

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let published = try XCTUnwrap(statuses.last)
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(published.phase, .idle)
        XCTAssertEqual(published.queuedCount, 2)
        XCTAssertEqual(published.transferringCount, 1)
    }

    func testReconcileOnLaunchRecoversHealthyFinalizedManifestWhenSiblingIsMalformed() async throws {
        let harness = try self.makeHarness()
        let healthyDirectory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .finalized,
            sensors: [.audio]
        )
        let malformedDirectory = harness.storage.rootURL
            .appendingPathComponent("20240416", isDirectory: true)
            .appendingPathComponent("120500_300", isDirectory: true)
        try FileManager.default.createDirectory(at: malformedDirectory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: harness.storage.manifestURL(directory: malformedDirectory))

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let catalog = await WatchCaptureStorageActor(
            paths: WatchCaptureStoragePaths(rootURL: harness.storage.rootURL),
            fileWriter: harness.storage.fileWriter
        ).scanCatalog(transactionClass: .maintenance)
        let healthy = try XCTUnwrap(catalog.entries.first { $0.directoryURL == healthyDirectory })
        XCTAssertEqual(healthy.manifest.state, .queued)
        XCTAssertEqual(catalog.rootState, .partial)
        XCTAssertEqual(catalog.issues.map(\.kind), [.manifestDecodeFailure])
        XCTAssertEqual(harness.engine.ownerPresentation.queuedCount, 1)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .manifestCatalogPartial)
    }

    func testReconcileOnLaunchEmptyDiskPublishesOneBaseline() async throws {
        let harness = try self.makeHarness()
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let published = try XCTUnwrap(statuses.last)
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(published.phase, .idle)
        XCTAssertEqual(published.queuedCount, 0)
        XCTAssertEqual(published.transferringCount, 0)
    }

    func testManifestScanFailureProducesRelayAdvisoryNotCaptureAttention() async throws {
        let harness = try self.makeHarness(fileWriter: FailingWatchFileWriter(failAppend: false, failContents: true))
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { status in
            statuses.append(status)
        }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let published = try XCTUnwrap(statuses.last)
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(published.phase, .idle)
        XCTAssertEqual(published.queuedCount, 0)
        XCTAssertEqual(published.transferringCount, 0)
        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .manifestCatalogUnavailable)
    }

    func testStartRefusesWhenMicrophoneDeniedWithoutWritingSegmentAndPresentationRoutesToSettings() async throws {
        let harness = try self.makeHarness(audioPermission: false, locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()

        let manifests = await self.catalogEntries(for: harness.storage)
        XCTAssertTrue(manifests.isEmpty)
        XCTAssertEqual(harness.engine.ownerPresentation.queuedCount, 0)
        XCTAssertTrue(harness.audioSession.setActiveCalls.isEmpty)
        XCTAssertEqual(harness.engine.ownerPresentation.settingsRoute, .microphone)
        XCTAssertEqual(harness.engine.ownerPresentation.startRefusalReason, .microphonePermissionDenied)
        let stateWord = watchFaceModel(for: harness.engine.ownerPresentation, isReachable: true).stateWord
        XCTAssertTrue(stateWord.contains("microphone"))
    }

    func testDeniedMicrophoneDoesNotRequestPermissionPrompt() async throws {
        let harness = try self.makeHarness(audioPermission: false, locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()

        XCTAssertEqual(harness.recorder.requestPermissionCallCount, 0)
        XCTAssertTrue(harness.audioSession.setActiveCalls.isEmpty)
    }

    func testMicrophonePermissionAndAudioArmFailuresHaveDistinctOutcomes() async throws {
        let notDetermined = try self.makeHarness(
            microphonePermission: .notDetermined,
            locationAuthorization: .authorized
        )
        notDetermined.recorder.requestPermissionResult = .denied
        notDetermined.engine.start(); await notDetermined.engine.settled()

        let denied = try self.makeHarness(audioPermission: false, locationAuthorization: .authorized)
        denied.engine.start(); await denied.engine.settled()

        let armFailure = try self.makeHarness(locationAuthorization: .authorized)
        armFailure.recorder.startError = ObserverError.unavailable(reason: "audio unavailable")
        armFailure.engine.start(); await armFailure.engine.settled()

        XCTAssertEqual(notDetermined.engine.ownerPresentation.startRefusalReason, .microphonePermissionNotDetermined)
        XCTAssertEqual(denied.engine.ownerPresentation.startRefusalReason, .microphonePermissionDenied)
        XCTAssertEqual(armFailure.engine.ownerPresentation.startRefusalReason, .audioArmFailed)
        XCTAssertFalse(armFailure.engine.ownerPresentation.isSessionRunning)
        let armFailureManifests = await self.catalogEntries(for: armFailure.storage)
        XCTAssertTrue(armFailureManifests.isEmpty)
    }










    func testStartStopsWhenLifetimeCounterIsUnreadable() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        let counterURL = harness.storage.rootURL.appendingPathComponent(WatchCaptureStorageActor.counterFileName)
        try await harness.storage.fileWriter.atomicReplaceFile(at: counterURL, with: Data("bad counter".utf8))

        harness.engine.start(); await harness.engine.settled()

        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
        let history = harness.storageActor
        let historyResult = await history.readSessionHistory(asOf: harness.clock.now())
        XCTAssertEqual(historyResult, .available([]))
    }

    func testRouteChangeWithoutSuitableInputTerminatesWithDetectedReason() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } })
        statuses.removeAll()
        harness.audioSession.hasSuitableInput = false
        harness.notificationCenter.post(name: AVAudioSession.routeChangeNotification, object: nil)
        await self.drain(until: { statuses.contains { $0.audioTerminalReason == .audioRouteUnavailable } })

        XCTAssertEqual(statuses.last?.audioTerminalReason, .audioRouteUnavailable)
        XCTAssertEqual(statuses.last?.audioTerminalDisposition, .detectedStoppedItself)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
    }

    func testMediaServicesLostAndResetTerminateWithDistinctReasons() async throws {
        let lost = try self.makeHarness(locationAuthorization: .denied)
        var lostStatuses: [WatchStatusContext] = []
        lost.engine.onPublishStatus = { lostStatuses.append($0) }
        lost.engine.start(); await lost.engine.settled()
        await self.drain(until: { lostStatuses.contains { $0.phase == .observing } })
        lostStatuses.removeAll()
        lost.notificationCenter.post(name: AVAudioSession.mediaServicesWereLostNotification, object: nil)
        await self.drain(until: { lostStatuses.contains { $0.audioTerminalReason == .audioMediaServicesLost } })

        let reset = try self.makeHarness(locationAuthorization: .denied)
        var resetStatuses: [WatchStatusContext] = []
        reset.engine.onPublishStatus = { resetStatuses.append($0) }
        reset.engine.start(); await reset.engine.settled()
        await self.drain(until: { resetStatuses.contains { $0.phase == .observing } })
        resetStatuses.removeAll()
        reset.notificationCenter.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        await self.drain(until: { resetStatuses.contains { $0.audioTerminalReason == .audioMediaServicesReset } })

        XCTAssertEqual(lostStatuses.last?.audioTerminalReason, .audioMediaServicesLost)
        XCTAssertEqual(resetStatuses.last?.audioTerminalReason, .audioMediaServicesReset)
    }

    func testDelayedAudioSessionNotificationsRemainBoundToFormerSession() async throws {
        for notification in self.delayedAudioSessionNotificationCases {
            let handoffs = AudioSessionNotificationHandoffProbe()
            let harness = try self.makeHarness(
                locationAuthorization: .denied,
                audioSessionNotificationHandoff: { operation in
                    handoffs.capture(operation)
                }
            )

            harness.engine.start()
            await self.settleCaptureEngine(harness.engine)
            let formerSource = try XCTUnwrap(harness.recorder.startSources.last)
            harness.notificationCenter.post(
                name: notification.name,
                object: nil,
                userInfo: notification.userInfo
            )
            XCTAssertEqual(handoffs.pendingCount, 1)

            harness.engine.stop()
            await self.settleCaptureEngine(harness.engine)
            harness.clock.advance(by: 1)
            harness.engine.start()
            await self.settleCaptureEngine(harness.engine)
            let currentSource = try XCTUnwrap(harness.recorder.startSources.last)
            XCTAssertNotEqual(formerSource.sessionID, currentSource.sessionID)

            let recordBeforeValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
            let recordBefore = try XCTUnwrap(recordBeforeValue)
            XCTAssertEqual(recordBefore.sessionID, currentSource.sessionID)
            XCTAssertEqual(recordBefore.state, .active)
            let storageBefore = try self.storageInventory(in: harness.storage)
            let presentationBefore = harness.engine.ownerPresentation
            let recorderStopsBefore = harness.recorder.stopCallCount
            let recorderIsRecordingBefore = harness.recorder.isRecording
            let audioSessionCallsBefore = harness.audioSession.setActiveCalls
            let locationStartsBefore = harness.locationProvider.startCallCount
            let locationStopsBefore = harness.locationProvider.stopCallCount
            let publications = self.capturePublications(in: harness)

            if notification.makesInputUnsuitable {
                harness.audioSession.hasSuitableInput = false
            }
            handoffs.releaseAll()
            XCTAssertEqual(handoffs.pendingCount, 0)
            await self.settleCaptureEngine(harness.engine)

            let recordAfter = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
            XCTAssertEqual(recordAfter, recordBefore)
            XCTAssertEqual(try self.storageInventory(in: harness.storage), storageBefore)
            XCTAssertEqual(harness.engine.ownerPresentation, presentationBefore)
            XCTAssertEqual(harness.recorder.stopCallCount, recorderStopsBefore)
            XCTAssertEqual(harness.recorder.isRecording, recorderIsRecordingBefore)
            XCTAssertEqual(harness.audioSession.setActiveCalls, audioSessionCallsBefore)
            XCTAssertEqual(harness.locationProvider.startCallCount, locationStartsBefore)
            XCTAssertEqual(harness.locationProvider.stopCallCount, locationStopsBefore)
            XCTAssertTrue(publications.statuses.isEmpty)
            XCTAssertTrue(publications.presentations.isEmpty)
        }
    }

    func testStaleInterruptionHandoffDoesNotCompactCurrentSessionInterruption() async throws {
        let handoffs = AudioSessionNotificationHandoffProbe()
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            audioSessionNotificationHandoff: { operation in
                handoffs.capture(operation)
            }
        )

        harness.engine.start(); await self.settleCaptureEngine(harness.engine)
        let formerSource = try XCTUnwrap(harness.recorder.startSources.last)
        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        XCTAssertEqual(handoffs.pendingCount, 1)

        harness.engine.stop(); await self.settleCaptureEngine(harness.engine)
        harness.clock.advance(by: 1)
        harness.engine.start(); await self.settleCaptureEngine(harness.engine)
        let currentSource = try XCTUnwrap(harness.recorder.startSources.last)
        XCTAssertNotEqual(formerSource.sessionID, currentSource.sessionID)

        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        XCTAssertEqual(handoffs.pendingCount, 2)
        handoffs.releaseAll()
        await self.settleCaptureEngine(harness.engine)

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.sessionID, currentSource.sessionID)
        XCTAssertEqual(record.state, .active)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertNotEqual(harness.engine.ownerPresentation.status, .active)
        XCTAssertEqual(harness.recorder.stopCallCount, 2)
    }

    func testBoundAudioSessionNotificationsTerminateNewCurrentSessionAfterRestart() async throws {
        for notification in self.audioSessionNotificationCases {
            let handoffs = AudioSessionNotificationHandoffProbe()
            let harness = try self.makeHarness(
                locationAuthorization: .denied,
                audioSessionNotificationHandoff: { operation in
                    handoffs.capture(operation)
                }
            )

            harness.engine.start()
            await self.settleCaptureEngine(harness.engine)
            let formerSource = try XCTUnwrap(harness.recorder.startSources.last)
            harness.engine.stop()
            await self.settleCaptureEngine(harness.engine)
            harness.clock.advance(by: 1)
            harness.engine.start()
            await self.settleCaptureEngine(harness.engine)
            let currentSource = try XCTUnwrap(harness.recorder.startSources.last)
            XCTAssertNotEqual(formerSource.sessionID, currentSource.sessionID)

            let publications = self.capturePublications(in: harness)
            let recorderStopsBefore = harness.recorder.stopCallCount
            if notification.makesInputUnsuitable {
                harness.audioSession.hasSuitableInput = false
            }
            harness.notificationCenter.post(
                name: notification.name,
                object: nil,
                userInfo: notification.userInfo
            )
            XCTAssertEqual(handoffs.pendingCount, 1)
            handoffs.releaseAll()
            XCTAssertEqual(handoffs.pendingCount, 0)
            await self.settleCaptureEngine(harness.engine)

            let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
            let record = try XCTUnwrap(recordValue)
            XCTAssertEqual(record.sessionID, currentSource.sessionID)
            XCTAssertEqual(record.state, .terminal)
            XCTAssertEqual(record.terminalReason, notification.reason)
            XCTAssertEqual(record.terminalDisposition, .detectedStoppedItself)
            XCTAssertEqual(harness.engine.ownerPresentation.terminalReason, notification.reason)
            XCTAssertEqual(harness.engine.ownerPresentation.terminalDisposition, .detectedStoppedItself)
            XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
            XCTAssertEqual(harness.recorder.stopCallCount, recorderStopsBefore + 1)
            XCTAssertEqual(
                publications.statuses.filter { $0.audioTerminalReason == notification.reason }.count,
                1
            )
        }
    }

    func testRecorderDelegateFailuresTerminateWithDistinctReasons() async throws {
        let finished = try self.makeHarness(locationAuthorization: .denied)
        var finishedStatuses: [WatchStatusContext] = []
        finished.engine.onPublishStatus = { finishedStatuses.append($0) }
        finished.engine.start(); await finished.engine.settled()
        await self.drain(until: { finishedStatuses.contains { $0.phase == .observing } })
        finishedStatuses.removeAll()
        let finishedSource = try XCTUnwrap(finished.recorder.startSources.last)
        finished.recorder.eventSink?.audioRecorderDidFinish(successfully: false, source: finishedSource)
        await self.drain(until: { finishedStatuses.contains { $0.audioTerminalReason == .audioFinishUnsuccessful } })

        let encoded = try self.makeHarness(locationAuthorization: .denied)
        var encodedStatuses: [WatchStatusContext] = []
        encoded.engine.onPublishStatus = { encodedStatuses.append($0) }
        encoded.engine.start(); await encoded.engine.settled()
        await self.drain(until: { encodedStatuses.contains { $0.phase == .observing } })
        encodedStatuses.removeAll()
        let encodedSource = try XCTUnwrap(encoded.recorder.startSources.last)
        encoded.recorder.eventSink?.audioRecorderEncodeError(nil, source: encodedSource)
        await self.drain(until: { encodedStatuses.contains { $0.audioTerminalReason == .audioEncodeError } })

        XCTAssertEqual(finishedStatuses.last?.audioTerminalReason, .audioFinishUnsuccessful)
        XCTAssertEqual(encodedStatuses.last?.audioTerminalReason, .audioEncodeError)
    }

    func testLivenessPollFailuresTerminateWithDistinctReasons() async throws {
        let stopped = try self.makeHarness(locationAuthorization: .denied)
        var stoppedStatuses: [WatchStatusContext] = []
        stopped.engine.onPublishStatus = { stoppedStatuses.append($0) }
        stopped.engine.start(); await stopped.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: stopped.clock) >= 2 })
        stopped.recorder.isRecording = false
        stopped.clock.advance(by: 15)
        await self.drain(until: { stoppedStatuses.contains { $0.audioTerminalReason == .audioRecorderStopped } })
        await stopped.engine.settled()

        let stalled = try self.makeHarness(locationAuthorization: .denied)
        var stalledStatuses: [WatchStatusContext] = []
        stalled.engine.onPublishStatus = { stalledStatuses.append($0) }
        stalled.engine.start(); await stalled.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: stalled.clock) >= 2 })
        stalled.recorder.currentTime = 5
        stalled.clock.advance(by: 15)
        await self.drain(until: { stalledStatuses.contains { $0.seq >= 2 } })
        stalledStatuses.removeAll()
        stalled.clock.advance(by: 15)
        await self.drain(until: { stalledStatuses.contains { $0.audioTerminalReason == .audioClockStalled } })
        await stalled.engine.settled()

        XCTAssertEqual(stoppedStatuses.last?.audioTerminalReason, .audioRecorderStopped)
        XCTAssertEqual(stalledStatuses.last?.audioTerminalReason, .audioClockStalled)
    }

    func testZeroClockTerminatesOnlyAfterBoundedRepeatedObservations() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        statuses.removeAll()

        harness.clock.advance(by: 15)
        await self.drain(until: { statuses.count >= 1 })
        harness.clock.advance(by: 15)
        await self.drain(until: { statuses.count >= 2 })

        XCTAssertFalse(statuses.contains { $0.audioTerminalReason == .audioClockStalled })

        harness.clock.advance(by: 15)
        await self.drain(until: { statuses.contains { $0.audioTerminalReason == .audioClockStalled } })
        await harness.engine.settled()

        XCTAssertEqual(statuses.last?.audioTerminalReason, .audioClockStalled)
        let history = harness.storageActor
        guard case let .available(entries) = await history.readSessionHistory(asOf: harness.clock.now()) else { return XCTFail("history unreadable") }
        XCTAssertGreaterThan(try XCTUnwrap(entries.first?.zeroAudioCurrentTimeObservationCount), 0)
    }

    func testTerminalHistorySurvivesRelaunchAndReconcileWritesProcessDeathEntry() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.engine.stop(); await harness.engine.settled()
        let history = harness.storageActor
        guard case let .available(stopped) = await history.readSessionHistory(asOf: harness.clock.now()) else { return XCTFail("history unreadable") }
        XCTAssertEqual(stopped.count, 1)
        XCTAssertTrue(try XCTUnwrap(stopped.first).isComplete)

        let active = WatchCaptureSessionRecord(
            sessionID: "process-death", startedAt: harness.clock.now(), state: .active,
            terminalReason: nil, terminalDisposition: nil, terminalAt: nil
        )
        try await harness.storageActor.writeSessionRecord(active, transactionClass: .captureSafety)
        let residueDirectory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: harness.clock.now(),
            state: .captured,
            sensors: [.audio]
        )
        try Data("aac".utf8).write(to: harness.storage.audioURL(directory: residueDirectory))
        let relaunchProbe = MockWatchAudioProbe()
        await relaunchProbe.setDuration(12.3, forPath: harness.storage.audioURL(directory: residueDirectory).path)
        let relaunchStorageActor = WatchCaptureStorageActor(
            paths: harness.storage.paths,
            fileWriter: harness.storage.fileWriter,
            audioProbe: relaunchProbe
        )
        let relaunch = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted), audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .denied),
            paths: harness.storage.paths,
            storageActor: relaunchStorageActor,
            clock: harness.clock,
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider(), notificationCenter: NotificationCenter()
        )
        relaunch.reconcileOnLaunch(); await relaunch.settled()
        guard case let .available(reconciled) = await history.readSessionHistory(asOf: harness.clock.now()) else { return XCTFail("history unreadable") }
        let entry = try XCTUnwrap(reconciled.first { $0.sessionID == "process-death" })
        XCTAssertEqual(entry.terminalReason, .processExitedWhileActive)
        XCTAssertEqual(entry.terminalDisposition, .inferredStoppedItself)
        XCTAssertEqual(entry.segmentsProduced, 1)
    }


    func testAudioSessionCategoryConfiguredForRecord() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        XCTAssertFalse(harness.audioSession.setCategoryCalls.isEmpty)
        let firstCall = try XCTUnwrap(harness.audioSession.setCategoryCalls.first)
        XCTAssertEqual(firstCall.category, .record)
        XCTAssertEqual(firstCall.mode, .measurement)
        XCTAssertEqual(firstCall.options, [])
    }

    func testInterruptionCanResumeFromActivationWhenEndedNotificationNeverArrives() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } })
        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await self.drain(until: { statuses.last?.phase == .idle })
        await harness.engine.settled()
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.recorder.startURLs.count, 1)

        harness.engine.resumeInterruptedAudioIfNeeded()
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.engine.ownerPresentation.status, .active)
    }

    func testInterruptionRetrySurvivesTransientReactivationFailure() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { harness.recorder.startURLs.count == 1 })
        let sleepersBeforeInterruption = self.pendingSleeperCount(in: harness.clock)

        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await self.drain(until: { harness.engine.ownerPresentation.status != .active })
        await harness.engine.settled()
        await self.drain(until: {
            self.pendingSleeperCount(in: harness.clock) > sleepersBeforeInterruption
        })
        let sleepersBeforeImmediateResume = self.pendingSleeperCount(in: harness.clock)
        harness.audioSession.activeErrors = [NSError(domain: "WatchCaptureTests.resume", code: 1)]
        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
        )
        await harness.engine.settled()

        XCTAssertEqual(harness.recorder.startURLs.count, 1)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        await self.drain(until: {
            self.pendingSleeperCount(in: harness.clock) > sleepersBeforeImmediateResume
        })
        harness.clock.advance(by: 2)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .active)
    }

    func testInterruptionRetryDelayBacksOffAndCapsAtOneMinute() {
        XCTAssertEqual((0 ... 7).map(WatchCaptureEngine.audioResumeRetryDelay), [1, 2, 5, 15, 30, 60, 60, 60])
    }

    func testOwnerStopDuringInterruptionCancelsRetryAndIsSoleTerminalFact() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { harness.clock.pendingSleeperCount >= 2 })
        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await self.drain(until: { harness.engine.ownerPresentation.status != .active })
        await harness.engine.settled()
        // Park the cancelled segment/heartbeat sleepers and the resume retry
        // before Stop, so the cancellation check cannot pass vacuously.
        await self.drain(until: { harness.clock.pendingSleeperCount >= 3 })

        harness.engine.stop(); await harness.engine.settled()
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.state, .terminal)
        XCTAssertEqual(record.terminalReason, .ownerStopped)
        XCTAssertEqual(record.terminalDisposition, .ownerStopped)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)

        await self.advanceCancelledSleepers(in: harness.clock)
        XCTAssertEqual(harness.recorder.startURLs.count, 1)
    }

    func testStalePreInterruptionRecorderCallbackCannotStopResumedCapture() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        let staleSource = try XCTUnwrap(harness.recorder.startSources.last)
        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await self.drain(until: { harness.engine.ownerPresentation.status != .active })
        harness.engine.resumeInterruptedAudioIfNeeded()
        await self.drain(until: { harness.recorder.startSources.count == 2 })

        harness.recorder.eventSink?.audioRecorderDidFinish(successfully: false, source: staleSource)
        await harness.engine.settled()

        XCTAssertEqual(harness.engine.ownerPresentation.status, .active)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertNil(harness.engine.ownerPresentation.terminalReason)
    }

    func testRelaunchDuringInterruptionDiscoversProcessExitDurably() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        harness.notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await self.drain(until: { harness.engine.ownerPresentation.status != .active })

        let relaunch = self.relaunchEngine(for: harness)
        relaunch.reconcileOnLaunch(); await relaunch.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.state, .terminal)
        XCTAssertEqual(record.terminalReason, .processExitedWhileActive)
        XCTAssertEqual(record.terminalDisposition, .inferredStoppedItself)
    }


    func testAppendFixInCallbackDurablyWritesBeforeFinalize() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()
        let first = Self.fix(time: Date(timeIntervalSince1970: 1_713_624_010))
        let second = Self.fix(time: Date(timeIntervalSince1970: 1_713_624_020), lat: 39.8)
        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first)
        let locationURL = harness.storage.locationURL(directory: entry.directoryURL)
        harness.locationProvider.emitFix(first)
        harness.locationProvider.emitFix(second)
        await self.drain(until: { (try? self.jsonLines(at: locationURL).count) == 3 })
        let lines = try self.jsonLines(at: locationURL)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[1]["schema"] as? String, "solstone.location.fix/1")
        XCTAssertEqual(lines[2]["lat"] as? Double, 39.8)
    }

    func testFinalizeRewritesHeaderFromDurableFixLog() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(Self.fix())
        harness.locationProvider.emitFix(Self.fix(lat: 39.8))
        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first)
        let header = try XCTUnwrap(self.jsonLines(at: harness.storage.locationURL(directory: entry.directoryURL)).first)
        XCTAssertEqual(header["schema"] as? String, "solstone.location.segment/1")
        XCTAssertEqual(header["platform"] as? String, "watchos")
        XCTAssertEqual(header["tier"] as? String, "light")
        XCTAssertEqual(header["accuracy"] as? String, "reduced")
        XCTAssertEqual(header["fix_count"] as? Int, 2)
        XCTAssertEqual(header["gap"] as? Bool, false)
    }

    func testLocationFixTailPreservesCallbackOrderAndFinalizationWaitsForAdmittedFixes() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let gate = WatchCaptureHoldGate()

        harness.engine.start(); await harness.engine.settled()
        let openedEntries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(openedEntries.first)
        let locationURL = harness.storage.locationURL(directory: entry.directoryURL)
        writer.appendLineGate = gate

        harness.locationProvider.emitFix(Self.fix(time: Date(timeIntervalSince1970: 1_713_624_010), lat: 10))
        await self.waitForGate(gate)
        harness.locationProvider.emitFix(Self.fix(time: Date(timeIntervalSince1970: 1_713_624_020), lat: 20))
        harness.engine.stop()

        writer.appendLineGate = nil
        await gate.release()
        await harness.engine.settled()

        let finalizedEntries = await self.catalogEntries(for: harness.storage)
        let finalized = try XCTUnwrap(finalizedEntries.first)
        let lines = try self.jsonLines(at: harness.storage.locationURL(directory: finalized.directoryURL))
        XCTAssertEqual(lines.first?["fix_count"] as? Int, 2)
        XCTAssertEqual(lines.dropFirst().map { $0["lat"] as? Double }, [10, 20])
        XCTAssertEqual(finalized.manifest.fixCount, 2)
    }

    func testLocationFixAfterTerminalizationDoesNotAppend() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(Self.fix(lat: 10))
        await harness.engine.settled()
        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first)
        let locationURL = harness.storage.locationURL(directory: entry.directoryURL)
        let before = try Data(contentsOf: locationURL)
        harness.locationProvider.emitFix(Self.fix(lat: 20))
        await harness.engine.settled()

        XCTAssertEqual(try Data(contentsOf: locationURL), before)
    }

    func testLocationAppendFailureRetainsEarlierDurableFixAndPartialManifest() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)

        harness.engine.start(); await harness.engine.settled()
        let openedEntries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(openedEntries.first)
        let locationURL = harness.storage.locationURL(directory: entry.directoryURL)
        harness.locationProvider.emitFix(Self.fix(lat: 10))
        await harness.engine.settled()
        writer.failNextAppendLine(at: locationURL)
        harness.locationProvider.emitFix(Self.fix(lat: 20))
        await harness.engine.settled()
        XCTAssertEqual(harness.engine.ownerPresentation.locationAdvisory, .writeFailed)

        harness.engine.stop(); await harness.engine.settled()

        let finalizedEntries = await self.catalogEntries(for: harness.storage)
        let finalized = try XCTUnwrap(finalizedEntries.first)
        let lines = try self.jsonLines(at: harness.storage.locationURL(directory: finalized.directoryURL))
        XCTAssertEqual(lines.first?["fix_count"] as? Int, 1)
        XCTAssertEqual(lines.dropFirst().map { $0["lat"] as? Double }, [10])
        XCTAssertTrue(finalized.manifest.partial)
        XCTAssertEqual(Set(finalized.manifest.sensors), [.audio, .location])
        XCTAssertEqual(finalized.manifest.fixCount, 1)
    }

    func testNotArmedStationaryCarryForwardAndStalledGapAreDistinct() async throws {
        let notArmed = try self.makeHarness(audioPermission: true, locationAuthorization: .denied)
        notArmed.engine.start(); await notArmed.engine.settled()
        notArmed.engine.stop(); await notArmed.engine.settled()
        let notArmedEntries = await self.catalogEntries(for: notArmed.storage)
        let notArmedEntry = try XCTUnwrap(notArmedEntries.first)
        XCTAssertFalse(notArmedEntry.manifest.sensors.contains(.location))
        let notArmedLocationExists = await notArmed.storage.fileWriter.fileExists(at: notArmed.storage.locationURL(directory: notArmedEntry.directoryURL))
        XCTAssertFalse(notArmedLocationExists)

        let stalled = try self.makeHarness(locationAuthorization: .authorized)
        stalled.engine.start(); await stalled.engine.settled()
        stalled.engine.stop(); await stalled.engine.settled()
        let stalledEntries = await self.catalogEntries(for: stalled.storage)
        let stalledManifest = try XCTUnwrap(stalledEntries.first?.manifest)
        XCTAssertEqual(stalledManifest.fixCount, 0)
        XCTAssertTrue(stalledManifest.gap)

        let writer = FailingWatchFileWriter(failAppend: false)
        let stationary = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        stationary.engine.start(); await stationary.engine.settled()
        stationary.locationProvider.emitFix(Self.fix())
        await stationary.engine.settled()
        // A catalog entry is visible before the successor's location log opens.
        // Hold that boundary so this test exercises the ordering even on an idle host.
        let gate = WatchCaptureHoldGate()
        writer.writeDataGateURL = stationary.storage.locationURL(directory: self.successorDirectory(in: stationary))
        writer.writeDataGate = gate
        await self.drain(until: { self.pendingSleeperCount(in: stationary.clock) >= 2 })
        stationary.clock.advance(by: 300)
        await self.waitForGate(gate)
        await self.drain(until: {
            (await self.catalogEntries(for: stationary.storage).count) == 2
        })
        let openingEntries = await self.catalogEntries(for: stationary.storage)
        XCTAssertTrue(openingEntries.contains { $0.manifest.state == .captured })
        await gate.open()
        // Stop can supersede an opening rollover. Let it finish before asserting
        // on the successor's carry-forward data.
        await stationary.engine.settled()
        stationary.engine.stop(); await stationary.engine.settled()
        let entries = await self.catalogEntries(for: stationary.storage)
        let locationLines = try entries.flatMap { entry in
            try self.jsonLines(at: stationary.storage.locationURL(directory: entry.directoryURL))
        }
        let stationaryFix = locationLines.first { ($0["stationary"] as? Bool) == true }
        XCTAssertNotNil(stationaryFix)
        XCTAssertTrue(entries.map(\.manifest).contains { $0.fixCount >= 1 && !$0.gap })
    }

    func testSunArcPresentationCoordinateClearingDoesNotDisturbLastKnownFixCarryForward() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        let retainedFix = Self.fix(lat: 10, lon: 20)

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(retainedFix)
        await self.drain(until: {
            harness.engine.sunArcPresentationCoordinate == SunArcCoordinate(latitude: 10, longitude: 20)
        })

        // Stop, then a fresh start, is a real lifecycle boundary that clears the
        // presentation coordinate (`clearTransientStateForStart` on start, and the
        // terminalize path on stop) — but `lastKnownFix` is never reset by either, so
        // it legitimately carries forward into the new session's first segment. A
        // provider failure alone would not fit here: it clears the coordinate but
        // leaves location armed on the *current* segment without opening a successor,
        // so there would be no second location.jsonl for the carry-forward to land in.
        harness.engine.stop(); await harness.engine.settled()
        XCTAssertNil(harness.engine.sunArcPresentationCoordinate)

        // Segment directory keys are second-granular on the started-at clock; without
        // advancing, the second start would collide with the first session's segment
        // directory instead of opening a genuinely new one.
        harness.clock.advance(by: 60)
        harness.engine.start(); await harness.engine.settled()
        XCTAssertNil(harness.engine.sunArcPresentationCoordinate)

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 2)
        var locationLines: [[String: Any]] = []
        for entry in entries {
            let locationURL = harness.storage.locationURL(directory: entry.directoryURL)
            guard await harness.storage.fileWriter.fileExists(at: locationURL) else { continue }
            locationLines += try self.jsonLines(at: locationURL)
        }
        let carriedForward = locationLines.first { ($0["stationary"] as? Bool) == true }
        XCTAssertEqual(carriedForward?["lat"] as? Double, retainedFix.lat)
        XCTAssertEqual(carriedForward?["lon"] as? Double, retainedFix.lon)
        XCTAssertEqual(carriedForward?["stationary"] as? Bool, true)
        XCTAssertNil(harness.engine.sunArcPresentationCoordinate)
    }

    // One silent AAC-LC packet from a synthetic 16 kHz mono source.
    private var silentPacket: Data {
        Data([0xff, 0xf1, 0x60, 0x40, 0x01, 0x7f, 0xfc, 0x01, 0x18, 0x20, 0x07])
    }

    func testKilledRecordingReachesPhoneAsOnePlayablePartial() async throws {
        let harness = try self.makeHarness()
        let directory = try await self.writeManifest(
            storage: harness.storage, startedAt: Date(timeIntervalSince1970: 1_713_624_000), state: .persisted, sensors: [.audio]
        )
        let original = await self.catalogEntries(for: harness.storage)
        let id = try XCTUnwrap(original.first?.manifest.id)
        let output = harness.storage.audioURL(directory: directory)
        let input = WatchAudioPackaging.recordingURL(for: output)
        var audio = Data()
        for _ in 0..<32 { audio.append(self.silentPacket) }
        try WatchAudioPackaging.package(audio).file.write(to: output)
        for _ in 0..<32 { audio.append(self.silentPacket) }
        audio.append(self.silentPacket.dropLast())
        try audio.write(to: input)
        harness.engine.reconcileOnLaunch()
        await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.manifest.id, id)
        XCTAssertTrue(entry.manifest.partial)
        XCTAssertFalse(entry.manifest.lost)
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertFalse(FileManager.default.fileExists(atPath: entry.directoryURL.appendingPathComponent("audio.aac").path))
        let promoted = try await harness.storageActor.promoteQueuedForRelay(entry)
        let bundle = self.tempDirectory.appendingPathComponent("transfer.plist")
        _ = try await harness.storageActor.prepareRelayTransfer(
            promoted.entry, bundleURL: bundle,
            attempt: WatchRelayAttemptRecord(segmentID: id, generation: 1, attemptID: UUID(), attemptStartedAt: Date())
        )
        let phone = self.tempDirectory.appendingPathComponent("phone")
        try await WatchSegmentBundleCodec.decode(
            bundleURL: bundle, expectedID: id, destinationDirectory: phone, fileWriter: harness.storage.fileWriter
        )
        let file = try AVAudioFile(forReading: phone.appendingPathComponent("audio.m4a"))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 70_000))
        try file.read(into: pcm)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(Double(pcm.frameLength) / 16_000, 4.096, accuracy: 0.15)
        XCTAssertEqual(entry.manifest.duration, Double(file.length) / 16_000, accuracy: 0.001)
    }

    // MARK: The app ended between a finished recording's folder and its manifest getting their final name

    private enum RenameZone: CaseIterable { case absent, null, stamped }

    private static let renamedStart = Date(timeIntervalSince1970: 1_713_624_000)

    /// Saves an unfinished recording the way the watch does, `offset` seconds in.
    @discardableResult
    private func saveUnfinished(
        in harness: Harness,
        offset: TimeInterval = 0,
        zone kind: RenameZone = .stamped,
        timeZone zone: TimeZone = .current,
        sensors: [WatchSensor] = [.audio],
        state: WatchSegmentState = .persisted,
        audio: Data? = nil
    ) async throws -> (manifest: WatchSegmentManifest, directory: URL) {
        let startedAt = Self.renamedStart.addingTimeInterval(offset)
        let day = harness.storage.paths.dayString(for: startedAt, timeZone: zone)
        let segment = harness.storage.paths.provisionalSegmentString(for: startedAt, timeZone: zone)
        let directory = try await harness.storageActor.prepareSegmentDirectory(day: day, segment: segment)
        let stamp = SegmentTimeZoneStamp(timeZone: zone, startedAt: startedAt)
        let manifest = WatchSegmentManifest(
            id: UUID(), day: day, segment: segment, startedAt: startedAt, duration: 0, sensors: sensors,
            partial: false, lost: false, gap: false, fixCount: 0, state: state,
            tz: kind == .stamped ? stamp.tz : nil,
            utcOffsetSeconds: kind == .stamped ? stamp.utcOffsetSeconds : nil,
            zoneSnapshotRecorded: kind != .absent
        )
        try await harness.storageActor.writeManifest(manifest, ensuringDirectory: false, transactionClass: .captureSafety)
        if sensors.contains(.audio) {
            let bytes = try audio ?? Data(contentsOf: self.cleanTwelveSeconds)
            try bytes.write(to: harness.storage.audioURL(directory: directory))
        }
        return (manifest, directory)
    }

    private var cleanTwelveSeconds: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AudioRecovery/clean12.m4a", isDirectory: false)
    }

    /// Another launch over the same disk, reading the real audio.
    private func relaunchAndRecover(_ harness: Harness, zone: TimeZone = .current) async {
        let actor = WatchCaptureStorageActor(paths: harness.storage.paths, fileWriter: harness.storage.fileWriter)
        let engine = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted),
            audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .authorized),
            paths: harness.storage.paths,
            storageActor: actor,
            clock: harness.clock,
            zoneSource: ScriptedWatchCaptureZoneSource(zone: zone),
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider(),
            notificationCenter: NotificationCenter()
        )
        engine.reconcileOnLaunch()
        await engine.settled()
    }

    private func catalog(_ harness: Harness) async -> WatchCaptureCatalog {
        await WatchCaptureStorageActor(paths: harness.storage.paths, fileWriter: harness.storage.fileWriter)
            .scanCatalog(transactionClass: .maintenance)
    }

    func testARecordingRenamedBeforeItsManifestIsRecoveredOnce() async throws {
        for kind in RenameZone.allCases {
            for failedWrite in [1, 2] {
                let writer = FailingWatchFileWriter(failAppend: false)
                let harness = try self.makeHarness(fileWriter: writer)
                let cut = try await self.saveUnfinished(in: harness, offset: 0.6, zone: kind)
                let neighbor = try await self.saveUnfinished(in: harness, offset: 300, zone: kind)
                let final = harness.storage.segmentDirectoryURL(
                    day: cut.manifest.day, segment: harness.storage.segmentString(for: cut.manifest.startedAt, durationSeconds: 12)
                )
                let manifestURL = harness.storage.manifestURL(directory: final)
                writer.failWriteData(at: manifestURL, ordinal: failedWrite)
                await self.relaunchAndRecover(harness)
                XCTAssertFalse(FileManager.default.fileExists(atPath: cut.directory.path), "it was renamed")
                if failedWrite == 1 {
                    XCTAssertEqual(self.readManifestSynchronously(at: manifestURL)?.segment, cut.manifest.segment)
                    let refused = await self.catalog(harness)
                    XCTAssertEqual(refused.issues.map(\.kind), [.pathMismatch])
                }

                for _ in 0..<2 {
                    await self.relaunchAndRecover(harness)
                    let after = await self.catalog(harness)
                    XCTAssertEqual(after.rootState, .complete, "\(kind) write \(failedWrite)")
                    XCTAssertEqual(after.entries.map(\.manifest.id), [cut.manifest.id, neighbor.manifest.id])
                    XCTAssertEqual(after.entries.map(\.manifest.state), [.queued, .queued])
                    let entry = try XCTUnwrap(after.entries.first)
                    XCTAssertEqual(entry.directoryURL.lastPathComponent, final.lastPathComponent)
                    XCTAssertEqual(entry.manifest.duration, 12, accuracy: 0.2)
                    XCTAssertFalse(entry.manifest.lost)
                    XCTAssertEqual(entry.manifest.startedAt, Self.renamedStart, "a start is saved in whole seconds")
                    XCTAssertEqual(entry.manifest.tz == nil, kind == .null)
                    XCTAssertEqual(
                        try Data(contentsOf: harness.storage.audioURL(directory: final)), try Data(contentsOf: self.cleanTwelveSeconds)
                    )
                }
            }
        }
    }

    func testARecordingPackagedAndRenamedBeforeItsManifestIsRecovered() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(fileWriter: writer)
        let cut = try await self.saveUnfinished(in: harness)
        let audioURL = harness.storage.audioURL(directory: cut.directory)
        try FileManager.default.removeItem(at: audioURL)
        var packets = Data()
        for _ in 0..<64 { packets.append(self.silentPacket) }
        try packets.write(to: WatchAudioPackaging.recordingURL(for: audioURL))
        let final = harness.storage.segmentDirectoryURL(
            day: cut.manifest.day, segment: harness.storage.segmentString(for: cut.manifest.startedAt, durationSeconds: 4)
        )
        writer.failWriteData(at: harness.storage.manifestURL(directory: final), ordinal: 1)
        await self.relaunchAndRecover(harness)
        XCTAssertEqual(self.readManifestSynchronously(at: harness.storage.manifestURL(directory: final))?.state, .persisted)
        let packaged = try Data(contentsOf: harness.storage.audioURL(directory: final))

        await self.relaunchAndRecover(harness)
        let after = await self.catalog(harness)
        XCTAssertEqual(after.rootState, .complete)
        XCTAssertEqual(after.entries.map(\.manifest.id), [cut.manifest.id])
        XCTAssertEqual(after.entries.map(\.manifest.state), [.queued])
        XCTAssertEqual(try Data(contentsOf: harness.storage.audioURL(directory: final)), packaged)
    }

    /// Its own second was taken, so it moved to the next one, over midnight.
    func testARecordingRenamedIntoTheNextDayIsRecovered() async throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(fileWriter: writer)
        let lastSecond = try XCTUnwrap(ISO8601DateFormatter().date(from: "2024-04-20T23:59:59Z"))
        let cut = try await self.saveUnfinished(
            in: harness, offset: lastSecond.timeIntervalSince(Self.renamedStart), timeZone: utc
        )
        XCTAssertEqual(cut.manifest.segment, "235959_1")
        let neighbor = try await harness.storageActor.prepareSegmentDirectory(day: "20240420", segment: "235959_30")
        try await harness.storageActor.writeManifest(
            WatchSegmentManifest(
                id: UUID(), day: "20240420", segment: "235959_30", startedAt: lastSecond, duration: 30, sensors: [.audio],
                partial: false, lost: false, gap: false, fixCount: 0, state: .queued, zoneSnapshotRecorded: true
            ),
            ensuringDirectory: false, transactionClass: .captureSafety
        )
        try Data([1]).write(to: harness.storage.audioURL(directory: neighbor))
        let final = harness.storage.segmentDirectoryURL(day: "20240421", segment: "000000_12")
        writer.failWriteData(at: harness.storage.manifestURL(directory: final), ordinal: 1)
        await self.relaunchAndRecover(harness, zone: utc)
        XCTAssertEqual(self.readManifestSynchronously(at: harness.storage.manifestURL(directory: final))?.day, "20240420")

        await self.relaunchAndRecover(harness, zone: utc)
        let after = await self.catalog(harness)
        XCTAssertEqual(after.rootState, .complete)
        XCTAssertEqual(after.entries.map(\.directoryURL.lastPathComponent), ["235959_30", "000000_12"])
        XCTAssertEqual(after.entries.last?.manifest.id, cut.manifest.id)
        XCTAssertEqual(after.entries.last?.manifest.state, .queued)
    }

    func testARenamedRecordingWithOnlyLocationKeepsTheLengthInItsName() async throws {
        // With sound declared, sound that could not be played was taken out before the rename. The
        // phone is told, unless the recording never finished opening.
        for (sensors, state) in [([WatchSensor.location], WatchSegmentState.persisted), ([.audio, .location], .persisted),
                                 ([.audio, .location], .captured)]
        {
            let harness = try self.makeHarness()
            let cut = try await self.saveUnfinished(in: harness, sensors: sensors, state: state)
            if sensors.contains(.audio) { try FileManager.default.removeItem(at: harness.storage.audioURL(directory: cut.directory)) }
            try await harness.storageActor.openLocationLogHeader(at: harness.storage.locationURL(directory: cut.directory))
            try await harness.storageActor.appendLocationFix(
                Self.fix(time: Self.renamedStart), at: harness.storage.locationURL(directory: cut.directory)
            )
            let segment = harness.storage.segmentString(for: cut.manifest.startedAt, durationSeconds: 290)
            _ = try await harness.storageActor.moveSegmentDirectoryIfNeeded(
                currentURL: cut.directory, day: cut.manifest.day, currentSegment: cut.manifest.segment, finalSegment: segment
            )
            await self.relaunchAndRecover(harness)
            let after = await self.catalog(harness)
            XCTAssertEqual(after.rootState, .complete)
            XCTAssertEqual(after.entries.map(\.manifest.segment), [segment])
            XCTAssertEqual(after.entries.first?.manifest.duration, 290)
            XCTAssertEqual(after.entries.first?.manifest.state, .queued)
            XCTAssertEqual(after.entries.first?.manifest.sensors, [.location])
            XCTAssertEqual(after.entries.first?.manifest.lost, sensors.contains(.audio) && state == .persisted)
        }
    }

    func testARenamedRecordingStillMarkedAsOpeningIsRecovered() async throws {
        let harness = try self.makeHarness()
        let cut = try await self.saveUnfinished(in: harness, state: .captured)
        let segment = harness.storage.segmentString(for: cut.manifest.startedAt, durationSeconds: 12)
        _ = try await harness.storageActor.moveSegmentDirectoryIfNeeded(
            currentURL: cut.directory, day: cut.manifest.day, currentSegment: cut.manifest.segment, finalSegment: segment
        )
        await self.relaunchAndRecover(harness)
        let after = await self.catalog(harness)
        XCTAssertEqual(after.rootState, .complete)
        XCTAssertEqual(after.entries.map(\.manifest.segment), [segment])
        XCTAssertEqual(after.entries.first?.manifest.state, .queued)
    }

    func testAFolderThatIsNotCertainlyTheSameRecordingStaysRefused() async throws {
        enum Doubt: CaseIterable {
            case originalStillThere, originalDamaged, otherLength, otherStart, otherDay, finished, damagedAudio, noAudio, otherZone, unknownZone
            case emptyLocation, unpackagedAudio
        }
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        for doubt in Doubt.allCases {
            let harness = try self.makeHarness()
            let old = doubt == .otherZone || doubt == .unknownZone || doubt == .originalDamaged
            let cut = try await self.saveUnfinished(
                in: harness, zone: old ? .absent : .stamped, timeZone: zone,
                sensors: doubt == .emptyLocation ? [.location] : doubt == .unpackagedAudio ? [.audio, .location] : [.audio],
                state: doubt == .finished ? .finalized : .persisted,
                audio: doubt == .damagedAudio ? Data("not audio".utf8) : nil
            )
            let paths = harness.storage.paths
            var day = cut.manifest.day
            var segment = paths.segmentString(for: cut.manifest.startedAt, durationSeconds: 12, timeZone: zone)
            switch doubt {
            case .otherLength: segment = paths.segmentString(for: cut.manifest.startedAt, durationSeconds: 300, timeZone: zone)
            case .otherStart: segment = paths.segmentString(
                    for: cut.manifest.startedAt.addingTimeInterval(60), durationSeconds: 12, timeZone: zone
                )
            case .otherDay: day = "20300101"
            default: break
            }
            let audioURL = harness.storage.audioURL(directory: cut.directory)
            if doubt == .emptyLocation || doubt == .unpackagedAudio {
                try Data((doubt == .emptyLocation ? "" : "{}\n").utf8).write(to: harness.storage.locationURL(directory: cut.directory))
            }
            if doubt == .unpackagedAudio {
                try FileManager.default.moveItem(at: audioURL, to: WatchAudioPackaging.recordingURL(for: audioURL))
            }
            let target = harness.storage.segmentDirectoryURL(day: day, segment: segment)
            if doubt == .originalStillThere || doubt == .originalDamaged {
                try FileManager.default.copyItem(at: cut.directory, to: target)
                // With the original refused for itself, nothing else shows that the recording has two folders.
                if doubt == .originalDamaged {
                    try Data("damaged".utf8).write(to: harness.storage.manifestURL(directory: cut.directory))
                }
            } else {
                if doubt == .noAudio { try FileManager.default.removeItem(at: audioURL) }
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: cut.directory, to: target)
            }
            let before = try FileManager.default.contentsOfDirectory(atPath: target.path).sorted().map {
                ($0, try Data(contentsOf: target.appendingPathComponent($0)))
            }
            let recovery = await WatchCaptureStorageActor(paths: paths, fileWriter: harness.storage.fileWriter).scanForRecovery(
                zone: doubt == .unknownZone ? nil : doubt == .otherZone ? TimeZone(identifier: "Europe/Berlin") : zone
            )
            XCTAssertEqual(recovery.rootState, .partial, "\(doubt)")
            XCTAssertEqual(
                recovery.entries.map(\.directoryURL.lastPathComponent),
                doubt == .originalStillThere ? [cut.directory.lastPathComponent] : [], "\(doubt)"
            )
            // A whole launch, which does write, leaves it alone too.
            let berlin = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
            if doubt != .unknownZone { await self.relaunchAndRecover(harness, zone: doubt == .otherZone ? berlin : zone) }
            let after = try FileManager.default.contentsOfDirectory(atPath: target.path).sorted().map {
                ($0, try Data(contentsOf: target.appendingPathComponent($0)))
            }
            XCTAssertEqual(after.map(\.0), before.map(\.0), "\(doubt)")
            XCTAssertEqual(after.map(\.1), before.map(\.1), "\(doubt)")
        }
    }

    // MARK: Checking that sound is still recording, across a five-minute change

    func testASlowSegmentChangeKeepsCheckingThatSoundIsRecording() async throws {
        for stopsDuringTheChange in [false, true] {
            let writer = FailingWatchFileWriter(failAppend: false)
            let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
            let publications = self.capturePublications(in: harness)
            harness.engine.start()
            await harness.engine.settled()
            await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
            let gate = WatchCaptureHoldGate()
            writer.writeDataGateURL = harness.storage.manifestURL(directory: self.successorDirectory(in: harness))
            writer.writeDataGateOrdinal = 2
            writer.writeDataGate = gate
            harness.clock.advance(by: WatchCaptureTiming.segmentDurationSeconds)
            await self.waitForGate(gate)
            await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })

            // A check falls due while the next segment is still opening.
            harness.clock.advance(by: 15)
            await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })
            if stopsDuringTheChange { harness.engine.stop() }
            publications.statuses.removeAll()
            writer.writeDataGateURL = nil
            await gate.release()
            await harness.engine.settled()
            if stopsDuringTheChange {
                XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
                XCTAssertFalse(publications.statuses.contains { $0.phase == .observing })
                await self.advanceCancelledSleepers(in: harness.clock)
                continue
            }
            XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)

            await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
            harness.recorder.currentTime = 5
            publications.statuses.removeAll()
            harness.clock.advance(by: 15)
            await self.drain(until: { publications.statuses.contains { $0.phase == .observing } })
            await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
            harness.clock.advance(by: 15)
            await self.drain(until: { publications.statuses.contains { $0.audioTerminalReason == .audioClockStalled } })
            await harness.engine.settled()
            XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        }
    }

    func testFailedPackagingKeepsAudioForRelaunch() async throws {
        let harness = try self.makeHarness()
        let directory = try await self.writeManifest(
            storage: harness.storage, startedAt: Date(timeIntervalSince1970: 1_713_624_000), state: .captured, sensors: [.audio, .location]
        )
        let input = WatchAudioPackaging.recordingURL(for: harness.storage.audioURL(directory: directory))
        var audio = Data()
        for _ in 0..<32 { audio.append(self.silentPacket) }
        var incompatible = audio
        incompatible[13] = 0x50
        var damagedLength = audio
        damagedLength[16 * self.silentPacket.count + 3] = 0x41
        var badPayload = audio
        for offset in stride(from: 7, to: audio.count, by: self.silentPacket.count) {
            badPayload.replaceSubrange(offset..<(offset + 4), with: [0xff, 0xff, 0xff, 0xff])
        }
        let original = await self.catalogEntries(for: harness.storage)
        let id = try XCTUnwrap(original.first?.manifest.id)
        for damaged in [incompatible, damagedLength, badPayload] {
            try damaged.write(to: input)
            let engine = self.relaunchEngine(for: harness)
            engine.reconcileOnLaunch()
            await engine.settled()
            let retained = await self.catalogEntries(for: harness.storage)
            XCTAssertEqual(retained.count, 1)
            let manifest = try XCTUnwrap(retained.first?.manifest)
            XCTAssertEqual(manifest.id, id)
            XCTAssertEqual(manifest.state, .captured)
            XCTAssertTrue(manifest.sensors.contains(.audio))
            XCTAssertEqual(try Data(contentsOf: input), damaged)
        }
        try audio.write(to: input)
        let next = self.relaunchEngine(for: harness)
        next.reconcileOnLaunch()
        await next.settled()
        let recovered = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(recovered.first?.manifest.id, id)
        XCTAssertEqual(recovered.first?.manifest.state, .queued)
        XCTAssertEqual(recovered.first?.manifest.sensors, [.audio])
    }

    func testPreFinalReadableAudioRecoversPartialQueued() async throws {
        let harness = try self.makeHarness()
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        let directory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .persisted,
            sensors: [.audio]
        )
        let audioURL = harness.storage.audioURL(directory: directory)
        try Data("aac".utf8).write(to: audioURL)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let manifest = try XCTUnwrap(entries.first?.manifest)
        XCTAssertEqual(manifest.state, .queued)
        XCTAssertTrue(manifest.partial)
        XCTAssertFalse(manifest.lost)
        XCTAssertEqual(manifest.duration, 12.3, accuracy: 0.001)
    }

    func testPreFinalUndecodableAudioMarksPartialLost() async throws {
        let harness = try self.makeHarness()
        let directory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .persisted,
            sensors: [.audio]
        )
        let audioURL = harness.storage.audioURL(directory: directory)
        try Data().write(to: audioURL)
        await harness.audioProbe.setDuration(nil, forPath: audioURL.path)

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertTrue(entry.manifest.partial)
        XCTAssertTrue(entry.manifest.lost)
        let audioExists = await harness.storage.fileWriter.fileExists(at: harness.storage.audioURL(directory: entry.directoryURL))
        XCTAssertFalse(audioExists)
    }

    func testFinalizeProbeMarksUndecodableAudioLost() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(Self.fix())
        let audioURL = try XCTUnwrap(harness.recorder.url)
        await harness.audioProbe.setDuration(nil, forPath: audioURL.path)
        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertTrue(entry.manifest.partial)
        XCTAssertTrue(entry.manifest.lost)
        let audioExists = await harness.storage.fileWriter.fileExists(at: harness.storage.audioURL(directory: entry.directoryURL))
        XCTAssertFalse(audioExists)
        let locationExists = await harness.storage.fileWriter.fileExists(at: harness.storage.locationURL(directory: entry.directoryURL))
        XCTAssertTrue(locationExists)
    }

    func testDecodableNonZeroAudioFinalizesHealthyWithoutLostPartial() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)

        harness.engine.start(); await harness.engine.settled()
        let audioURL = try XCTUnwrap(harness.recorder.url)
        await harness.audioProbe.setDuration(123, forPath: audioURL.path)
        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let manifest = try XCTUnwrap(entries.first?.manifest)
        XCTAssertEqual(manifest.state, .queued)
        XCTAssertFalse(manifest.partial)
        XCTAssertFalse(manifest.lost)
        XCTAssertEqual(manifest.duration, 123, accuracy: 0.001)
    }

    func testZeroElapsedAudioStartFailureDiscardsOnlyCarryForwardSegment() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(Self.fix())
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.recorder.startError = ObserverError.unavailable(reason: "audio unavailable")
        harness.clock.advance(by: 300)
        await self.drain(until: { statuses.contains { $0.audioTerminalReason == .audioStartFailed } })
        await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.manifest.state, .queued)
        XCTAssertEqual(entries.first?.manifest.fixCount, 1)
        XCTAssertEqual(statuses.last?.audioTerminalReason, .audioStartFailed)
    }

    func testRolloverReopenDeniedMicrophoneUsesGrantCopyAndRoute() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(Self.fix())
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.recorder.microphonePermission = .denied
        harness.recorder.startError = ObserverError.unavailable(reason: "platform denied microphone")
        harness.clock.advance(by: 300)
        await self.drain(until: { statuses.contains { $0.audioTerminalReason == .microphonePermissionRevoked } })
        await harness.engine.settled()

        XCTAssertEqual(statuses.last?.audioTerminalReason, .microphonePermissionRevoked)
        XCTAssertEqual(harness.engine.ownerPresentation.settingsRoute, .microphone)
    }

    func testElapsedLocationCoverageSegmentIsNeverDiscarded() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(Self.fix())
        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.manifest.state, .queued)
        XCTAssertEqual(entries.first?.manifest.fixCount, 1)
    }

    func testLocationWriteFailureFinalizesPartialAndFlagsLocationCoverage() async throws {
        let fileWriter = FailingWatchFileWriter(failAppend: true)
        let harness = try self.makeHarness(
            locationAuthorization: .authorized,
            fileWriter: fileWriter
        )

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(Self.fix())
        await self.drain(until: { harness.engine.ownerPresentation.locationAdvisory == .writeFailed })
        let degraded = harness.engine.ownerPresentation
        XCTAssertEqual(degraded.status, .active)
        XCTAssertEqual(degraded.locationAdvisory, .writeFailed)
        XCTAssertTrue(degraded.isSessionRunning)
        harness.engine.stop(); await harness.engine.settled()

        let presentation = harness.engine.ownerPresentation
        XCTAssertEqual(presentation.status, .off)
        XCTAssertEqual(presentation.locationAdvisory, .writeFailed)
        XCTAssertFalse(presentation.isSessionRunning)
        let entries = await self.catalogEntries(for: harness.storage)
        let manifest = try XCTUnwrap(entries.first?.manifest)
        XCTAssertTrue(manifest.partial)
        XCTAssertNotNil(manifest.failureReason)
    }

    func testAudioStartObserverErrorPassesThroughToWatchFace() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.recorder.startError = ObserverError.unavailable(reason: "audio unavailable")

        harness.engine.start(); await harness.engine.settled()

        XCTAssertEqual(
            harness.engine.ownerPresentation.status,
            .needsAttention(.unavailable(reason: SourceVocabulary.watchMicrophoneUnavailable))
        )
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        let stateWord = watchFaceModel(for: harness.engine.ownerPresentation, isReachable: true).stateWord
        XCTAssertEqual(stateWord, SourceVocabulary.watchMicrophoneUnavailable)
        XCTAssertFalse(stateWord.contains("unavailable("))
        XCTAssertFalse(stateWord.contains("\""))
    }

    func testFailureMapperKeepsDiskFullChecksAndGenericFallback() async {
        let posixDiskFull = WatchCaptureFailureMapper.observerError(
            for: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        )
        let cocoaDiskFull = WatchCaptureFailureMapper.observerError(
            for: NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        )
        let genericError = NSError(domain: "WatchCaptureTests.generic", code: 7)

        XCTAssertEqual(posixDiskFull, .diskFull)
        XCTAssertEqual(posixDiskFull.message, "storage is full")
        XCTAssertEqual(cocoaDiskFull, .diskFull)
        XCTAssertEqual(cocoaDiskFull.message, "storage is full")
        XCTAssertEqual(
            WatchCaptureFailureMapper.observerError(for: genericError),
            .unavailable(reason: SourceVocabulary.watchGenericUnavailable)
        )
    }

    func testSensorFailureDoesNotCrashAndAudioKeepsRollingWithLocationCoverageFlag() async throws {
        let harness = try self.makeHarness(
            audioPermission: true,
            locationAuthorization: .authorized,
            fileWriter: FailingWatchFileWriter(failAppend: true)
        )

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.locationProvider.emitFix(Self.fix())
        await self.drain(until: { harness.engine.ownerPresentation.locationAdvisory == .writeFailed })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()

        XCTAssertEqual(harness.recorder.startURLs.count, 2)
        let presentation = harness.engine.ownerPresentation
        XCTAssertTrue(presentation.isSessionRunning)
        XCTAssertEqual(presentation.status, .active)
        XCTAssertEqual(presentation.locationAdvisory, .writeFailed)
    }

    func testLocationAuthorizationLossKeepsAudioRunningAndFlagsLocationCoverage() async throws {
        let harness = try self.makeHarness(audioPermission: true, locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.locationProvider.emitAuthorization(.denied)
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()

        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        XCTAssertEqual(harness.recorder.startURLs.count, 2)
        let presentation = harness.engine.ownerPresentation
        XCTAssertTrue(presentation.isSessionRunning)
        XCTAssertEqual(presentation.status, .active)
        XCTAssertEqual(presentation.locationAdvisory, .authorizationLost)
    }

    func testLocationCoverageClearsOnlyAfterSuccessfulFixAppend() async throws {
        let harness = try self.makeHarness(audioPermission: true, locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFailure(NSError(domain: "WatchCaptureTests.location", code: 1))
        await self.drain(until: { harness.engine.ownerPresentation.locationAdvisory == .providerFailed })
        XCTAssertEqual(harness.engine.ownerPresentation.locationAdvisory, .providerFailed)
        harness.engine.stop(); await harness.engine.settled()
        XCTAssertEqual(harness.engine.ownerPresentation.locationAdvisory, .providerFailed)
        harness.engine.start(); await harness.engine.settled()
        XCTAssertEqual(harness.engine.ownerPresentation.locationAdvisory, .providerFailed)
        harness.locationProvider.emitFix(Self.fix())
        await self.drain(until: { harness.engine.ownerPresentation.locationAdvisory == nil })
        XCTAssertNil(harness.engine.ownerPresentation.locationAdvisory)
    }

    func testLocationCoverageFailuresDoNotChangeCaptureState() async throws {
        let writeFailure = try self.makeHarness(
            audioPermission: true,
            locationAuthorization: .authorized,
            fileWriter: FailingWatchFileWriter(failAppend: true)
        )
        writeFailure.engine.start(); await writeFailure.engine.settled()
        writeFailure.locationProvider.emitFix(Self.fix())

        let authorization = try self.makeHarness(audioPermission: true, locationAuthorization: .authorized)
        authorization.engine.start(); await authorization.engine.settled()
        authorization.locationProvider.emitAuthorization(.denied)

        let provider = try self.makeHarness(audioPermission: true, locationAuthorization: .authorized)
        provider.engine.start(); await provider.engine.settled()
        provider.locationProvider.emitFailure(NSError(domain: "WatchCaptureTests.location", code: 1))

        XCTAssertEqual(writeFailure.engine.ownerPresentation.status, .active)
        XCTAssertEqual(writeFailure.engine.ownerPresentation.locationAdvisory, .writeFailed)
        XCTAssertEqual(authorization.engine.ownerPresentation.status, .active)
        XCTAssertEqual(authorization.engine.ownerPresentation.locationAdvisory, .authorizationLost)
        XCTAssertEqual(provider.engine.ownerPresentation.status, .active)
        XCTAssertEqual(provider.engine.ownerPresentation.locationAdvisory, .providerFailed)
    }

    func testOwnerStopFinalizesCurrentSegmentAndDeactivatesSessionOnce() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)

        harness.engine.start(); await harness.engine.settled()
        harness.engine.stop(); await harness.engine.settled()

        XCTAssertEqual(harness.audioSession.setActiveCalls, [true, false])
        let entries = await self.catalogEntries(for: harness.storage)
        let manifest = try XCTUnwrap(entries.first?.manifest)
        XCTAssertEqual(manifest.state, .queued)
    }

    func testRelaunchReconciliationDoesNotResumeSession() async throws {
        let harness = try self.makeHarness()
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        let directory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .persisted,
            sensors: [.audio]
        )
        let audioURL = harness.storage.audioURL(directory: directory)
        try Data("aac".utf8).write(to: audioURL)
        await harness.audioProbe.setDuration(42, forPath: audioURL.path)

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
        XCTAssertTrue(harness.audioSession.setActiveCalls.isEmpty)
        XCTAssertEqual(harness.engine.ownerPresentation.queuedCount, 1)
    }

    func testSessionRecordWriteUsesAtomicReplaceFile() async throws {
        let fileWriter = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: fileWriter)

        harness.engine.start(); await harness.engine.settled()

        let recordURL = harness.storage.rootURL.appendingPathComponent(WatchCaptureStoragePaths.sessionRecordFileName)
        XCTAssertTrue(fileWriter.atomicReplaceURLs.contains(recordURL))
        XCTAssertFalse(fileWriter.writeDataURLs.contains(recordURL))
        XCTAssertFalse(fileWriter.readDataURLs.contains(recordURL))
    }

    func testSessionRecordWriteFailureTerminatesAndPublishesPersistenceAdvisory() async throws {
        let fileWriter = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: fileWriter)

        harness.engine.start(); await harness.engine.settled()
        fileWriter.failAtomicReplace = true
        harness.engine.stop(); await harness.engine.settled()

        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
        XCTAssertTrue(fileWriter.atomicReplaceURLs.contains(harness.storage.rootURL.appendingPathComponent(WatchCaptureStoragePaths.sessionRecordFileName)))
    }

    func testReconcileActiveRecordWriteFailurePublishesPersistenceAdvisory() async throws {
        let fileWriter = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(fileWriter: fileWriter)
        let record = WatchCaptureSessionRecord(
            sessionID: "session-1",
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil
        )
        try await harness.storageActor.writeSessionRecord(record, transactionClass: .captureSafety)
        fileWriter.failAtomicReplace = true
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        XCTAssertEqual(statuses.last?.audioTerminalReason, .processExitedWhileActive)
        XCTAssertEqual(statuses.last?.audioTerminalDisposition, .inferredStoppedItself)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
    }

    func testTerminalStorageFailureStillPublishesAndPreservesTerminalFact() async throws {
        let fileWriter = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: fileWriter)
        var statuses: [WatchStatusContext] = []
        var presentations: [WatchCaptureOwnerPresentation] = []
        harness.engine.onPublishStatus = { statuses.append($0) }
        harness.engine.onPresentationChanged = { presentations.append($0) }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } })
        statuses.removeAll()
        presentations.removeAll()
        fileWriter.failWriteData = true
        harness.engine.stop(); await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.terminalReason, .ownerStopped)
        XCTAssertEqual(record.terminalDisposition, .ownerStopped)
        XCTAssertNotNil(record.terminalAt)
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        XCTAssertEqual(statuses.last?.phase, .idle)
        XCTAssertEqual(statuses.last?.audioTerminalReason, .ownerStopped)
        XCTAssertTrue(presentations.contains { !$0.isSessionRunning && $0.status == .off })
        XCTAssertEqual(harness.audioSession.setActiveCalls.last, false)
    }




    func testUndecodableSessionRecordFailsClosedAndSurfacesTerminalFact() async throws {
        let harness = try self.makeHarness()
        try await harness.storage.fileWriter.atomicReplaceFile(
            at: harness.storage.rootURL.appendingPathComponent(WatchCaptureStoragePaths.sessionRecordFileName),
            with: Data("{".utf8)
        )
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        XCTAssertEqual(statuses.last?.audioTerminalReason, .processExitedWhileActive)
        XCTAssertEqual(statuses.last?.audioTerminalDisposition, .inferredStoppedItself)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .sessionRecordUnreadable)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        do {
            _ = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
            XCTFail("expected corrupt session record to remain unreadable")
        } catch {
        }
        harness.engine.start()
        await harness.engine.settled()
        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
    }

    func testReconcileActiveRecordReportsInferredStoppedItselfOnce() async throws {
        let harness = try self.makeHarness()
        let record = WatchCaptureSessionRecord(
            sessionID: "session-1",
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil
        )
        try await harness.storageActor.writeSessionRecord(record, transactionClass: .captureSafety)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        XCTAssertEqual(statuses.last?.sessionID, "session-1")
        XCTAssertEqual(statuses.last?.audioTerminalReason, .processExitedWhileActive)
        XCTAssertEqual(statuses.last?.audioTerminalDisposition, .inferredStoppedItself)
    }

    func testReconcileActiveRecordWithStartTimeHistoryPublishesStoppedItselfStatus() async throws {
        let harness = try self.makeHarness()
        let t0 = Date(timeIntervalSince1970: 1_713_624_000)
        let record = WatchCaptureSessionRecord(
            sessionID: "session-1",
            startedAt: t0,
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil
        )
        try await harness.storageActor.writeSessionRecord(record, transactionClass: .captureSafety)
        let historyEntry = self.startTimeHistoryEntry(id: "session-1", startedAt: t0)
        try await harness.storageActor.upsertSessionHistory(historyEntry, asOf: t0, transactionClass: .captureSafety)

        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let published = try XCTUnwrap(statuses.last)
        XCTAssertEqual(published.audioTerminalReason, .processExitedWhileActive)
        XCTAssertEqual(published.audioTerminalDisposition, .inferredStoppedItself)

        let now = harness.clock.now()
        let recordingStatus = watchRecordingStatus(context: published, now: now, lastReceivedAt: now)
        XCTAssertEqual(recordingStatus, .stoppedItself(.audioCouldNotBeConfirmed))
    }

    func testRepeatedReconcilePreservesTerminalFactAcrossFreshEngine() async throws {
        let harness = try self.makeHarness()
        let t0 = Date(timeIntervalSince1970: 1_713_624_000)
        let record = WatchCaptureSessionRecord(
            sessionID: "session-1",
            startedAt: t0,
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil
        )
        try await harness.storageActor.writeSessionRecord(record, transactionClass: .captureSafety)
        let historyEntry = self.startTimeHistoryEntry(id: "session-1", startedAt: t0)
        try await harness.storageActor.upsertSessionHistory(historyEntry, asOf: t0, transactionClass: .captureSafety)

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        guard case let .available(afterFirstEntries) = await harness.storageActor.readSessionHistory(asOf: harness.clock.now()) else {
            return XCTFail("history unreadable")
        }
        let afterFirstEntry = try XCTUnwrap(afterFirstEntries.first { $0.sessionID == "session-1" })
        let afterFirstRecordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let afterFirstRecord = try XCTUnwrap(afterFirstRecordValue)

        let relaunchEngine = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted),
            audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .authorized),
            paths: harness.storage.paths,
            storageActor: harness.storageActor,
            clock: MockObserverClock(now: Date(timeIntervalSince1970: 1_713_624_100)),
            notificationCenter: NotificationCenter()
        )

        relaunchEngine.reconcileOnLaunch(); await relaunchEngine.settled()

        let afterSecondRecordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let afterSecondRecord = try XCTUnwrap(afterSecondRecordValue)
        XCTAssertEqual(afterSecondRecord.terminalReason, afterFirstRecord.terminalReason)
        XCTAssertEqual(afterSecondRecord.terminalDisposition, afterFirstRecord.terminalDisposition)
        XCTAssertEqual(afterSecondRecord.terminalAt, afterFirstRecord.terminalAt)

        guard case let .available(afterSecondEntries) = await harness.storageActor.readSessionHistory(asOf: harness.clock.now()) else {
            return XCTFail("history unreadable")
        }
        let afterSecondEntry = try XCTUnwrap(afterSecondEntries.first { $0.sessionID == "session-1" })
        XCTAssertEqual(afterSecondEntry.terminalReason, afterFirstEntry.terminalReason)
        XCTAssertEqual(afterSecondEntry.terminalDisposition, afterFirstEntry.terminalDisposition)
        XCTAssertEqual(afterSecondEntry.terminalAt, afterFirstEntry.terminalAt)
    }



    private func startTimeHistoryEntry(
        id: String,
        startedAt: Date
    ) -> WatchCaptureSessionHistoryEntry {
        WatchCaptureSessionHistoryEntry(
            sessionID: id,
            startedAt: startedAt,
            terminalAt: nil,
            terminalReason: nil,
            terminalDisposition: nil,
            startRefusalReason: nil,
            settingsRoute: nil,
            audioArmed: false,
            audioSessionIsActive: false,
            locationArmed: false,
            segmentsProduced: 0,
            batteryLevelAtEnd: nil,
            batteryStateAtEnd: nil,
            lowPowerModeEnabledAtEnd: nil,
            thermalStateAtEnd: nil,
            lastVerifiedAudioAt: nil,
            lastAudioCurrentTime: nil,
            zeroAudioCurrentTimeObservationCount: nil,
            locationAdvisory: nil,
            persistenceAdvisory: nil
        )
    }


    func testReconcileCleanOwnerStopDoesNotReportStoppedItself() async throws {
        let harness = try self.makeHarness()
        let record = WatchCaptureSessionRecord(
            sessionID: "session-1",
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .terminal,
            terminalReason: .ownerStopped,
            terminalDisposition: .ownerStopped,
            terminalAt: Date(timeIntervalSince1970: 1_713_624_030)
        )
        try await harness.storageActor.writeSessionRecord(record, transactionClass: .captureSafety)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        XCTAssertNotEqual(statuses.last?.audioTerminalDisposition, .inferredStoppedItself)
    }

    func testReconcileAbsentSessionRecordDoesNotReportStoppedItself() async throws {
        let harness = try self.makeHarness()
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        XCTAssertNil(statuses.last?.audioTerminalReason)
        XCTAssertNil(statuses.last?.audioTerminalDisposition)
        let sessionRecord = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        XCTAssertNil(sessionRecord)
    }

    func testReconcilingSameTerminalRecordTwiceKeepsStableFact() async throws {
        let harness = try self.makeHarness()
        let terminalAt = Date(timeIntervalSince1970: 1_713_624_030)
        let record = WatchCaptureSessionRecord(
            sessionID: "session-1",
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .terminal,
            terminalReason: .processExitedWhileActive,
            terminalDisposition: .inferredStoppedItself,
            terminalAt: terminalAt
        )
        try await harness.storageActor.writeSessionRecord(record, transactionClass: .captureSafety)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()
        let afterFirstValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let afterFirst = try XCTUnwrap(afterFirstValue)
        harness.engine.reconcileOnLaunch(); await harness.engine.settled()
        let afterSecondValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let afterSecond = try XCTUnwrap(afterSecondValue)

        // The owner sees the terminal fact on every reconcile, not just the first —
        // there is no "already told them once" gate.
        XCTAssertEqual(statuses.filter { $0.audioTerminalDisposition == .inferredStoppedItself }.count, 2)
        XCTAssertEqual(afterFirst.terminalReason, .processExitedWhileActive)
        XCTAssertEqual(afterSecond.terminalReason, .processExitedWhileActive)
        XCTAssertEqual(afterFirst.terminalAt, terminalAt)
        XCTAssertEqual(afterSecond.terminalAt, terminalAt)
    }



    func testStartThenStopBeforePumpHasNoStartEffects() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        var presentations: [WatchCaptureOwnerPresentation] = []
        harness.engine.onPresentationChanged = { presentations.append($0) }

        harness.engine.start()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .enrolling)
        harness.engine.stop()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
        await harness.engine.settled()

        let history = harness.storageActor
        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
        XCTAssertTrue(harness.audioSession.setActiveCalls.isEmpty)
        XCTAssertEqual(harness.locationProvider.startCallCount, 0)
        let sessionRecord = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        XCTAssertNil(sessionRecord)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.storage.rootURL.path))
        let historyResult = await history.readSessionHistory(asOf: harness.clock.now())
        XCTAssertEqual(historyResult, .available([]))
        let historyCounter = await history.readSessionHistoryCounter()
        XCTAssertNil(historyCounter)
        XCTAssertEqual(self.pendingSleeperCount(in: harness.clock), 0)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(presentations.map(\.status), [.enrolling, .off])

    }

    func testRunningStartThenStopBeforePumpTerminalizesLiveSessionOnce() async throws {
        let handoffs = AudioSessionNotificationHandoffProbe()
        let harness = try self.makeHarness(
            locationAuthorization: .authorized,
            audioSessionNotificationHandoff: { handoffs.capture($0) }
        )
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { harness.clock.pendingSleeperCount >= 2 })
        let sessionIDValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(sessionIDValue).sessionID

        harness.engine.start()
        harness.engine.stop()
        await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.sessionID, sessionID)
        XCTAssertEqual(record.state, .terminal)
        XCTAssertEqual(record.terminalReason, .ownerStopped)
        XCTAssertEqual(record.terminalDisposition, .ownerStopped)
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        XCTAssertFalse(harness.recorder.isRecording)
        XCTAssertEqual(harness.audioSession.setActiveCalls.filter { !$0 }.count, 1)
        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)

        harness.notificationCenter.post(name: AVAudioSession.mediaServicesWereLostNotification, object: nil)
        XCTAssertEqual(handoffs.pendingCount, 0)
        handoffs.releaseAll()
        await self.advanceCancelledSleepers(in: harness.clock)
        await harness.engine.settled()
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
    }

    func testStartWhileRunningDoesNotRegressPresentation() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.engine.start()
        await harness.engine.settled()
        let runningPresentation = harness.engine.ownerPresentation

        harness.engine.start()

        XCTAssertEqual(harness.engine.ownerPresentation, runningPresentation)
        await harness.engine.settled()
        XCTAssertEqual(harness.recorder.startURLs.count, 1)
    }




    func testRecorderTerminalSourcesIgnorePriorSessionAndClaimCurrentExactlyOnce() async throws {
        let cases: [(WatchCaptureTerminalReason, @MainActor (Harness, WatchCaptureSourceToken) -> Void)] = [
            (.audioFinishUnsuccessful, { harness, source in
                harness.recorder.eventSink?.audioRecorderDidFinish(successfully: false, source: source)
            }),
            (.audioEncodeError, { harness, source in
                harness.recorder.eventSink?.audioRecorderEncodeError(nil, source: source)
            }),
        ]

        for (reason, deliver) in cases {
            let harness = try self.makeHarness(locationAuthorization: .denied)
            harness.engine.start(); await harness.engine.settled()
            let priorSource = try XCTUnwrap(harness.recorder.startSources.last)
            harness.engine.stop(); await harness.engine.settled()
            harness.engine.start(); await harness.engine.settled()
            let currentSource = try XCTUnwrap(harness.recorder.startSources.last)
            let stopsBeforeOldTerminal = harness.recorder.stopCallCount

            deliver(harness, priorSource)
            await harness.engine.settled()
            XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning, "\(reason)")
            XCTAssertEqual(harness.recorder.stopCallCount, stopsBeforeOldTerminal, "\(reason)")

            deliver(harness, currentSource)
            deliver(harness, currentSource)
            await harness.engine.settled()

            let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
            let record = try XCTUnwrap(recordValue)
            XCTAssertEqual(record.terminalReason, reason)
            XCTAssertEqual(record.terminalDisposition, .detectedStoppedItself)
            XCTAssertEqual(harness.recorder.stopCallCount, stopsBeforeOldTerminal + 1)
        }
    }

    func testCurrentProductionRecorderFinishTerminalizesAndClosesOnce() async throws {
        let harness = try self.makeProductionAudioHarness()
        harness.engine.start()
        await harness.engine.settled()
        let handle = try XCTUnwrap(harness.recorders.latest)
        handle.telemetry.reportedCurrentTime = 42
        let audioURL = try XCTUnwrap(handle.recorder?.url).deletingPathExtension().appendingPathExtension("m4a")
        await harness.audioProbe.setDuration(nil, forPath: audioURL.path)
        handle.recorder?.stopCallback = .unsuccessfulFinish
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        let deliveriesBefore = harness.deliveries.count

        handle.recorder?.fireFinish(successfully: false)
        await self.drain(until: { harness.deliveries.count >= deliveriesBefore + 2 })
        await harness.engine.settled()
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.terminalReason, .audioFinishUnsuccessful)
        XCTAssertEqual(record.terminalDisposition, .detectedStoppedItself)
        XCTAssertEqual(handle.telemetry.stopCallCount, 1)
        XCTAssertEqual(publications.statuses.filter { $0.audioTerminalReason == .audioFinishUnsuccessful }.count, 1)
        let manifestValue = await self.catalogEntries(for: harness.storage).first?.manifest
        let manifest = try XCTUnwrap(manifestValue)
        XCTAssertEqual(manifest.duration, 42)
        await self.drain(until: { handle.isReleased })
    }

    func testCurrentProductionRecorderEncodeErrorTerminalizesAndClosesOnce() async throws {
        let harness = try self.makeProductionAudioHarness()
        harness.engine.start()
        await harness.engine.settled()
        let handle = try XCTUnwrap(harness.recorders.latest)
        handle.telemetry.reportedCurrentTime = 42
        let audioURL = try XCTUnwrap(handle.recorder?.url).deletingPathExtension().appendingPathExtension("m4a")
        await harness.audioProbe.setDuration(nil, forPath: audioURL.path)
        handle.recorder?.stopCallback = .unsuccessfulFinish
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        let deliveriesBefore = harness.deliveries.count

        handle.recorder?.fireEncodeError()
        await self.drain(until: { harness.deliveries.count >= deliveriesBefore + 2 })
        await harness.engine.settled()
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.terminalReason, .audioEncodeError)
        XCTAssertEqual(record.terminalDisposition, .detectedStoppedItself)
        XCTAssertEqual(handle.telemetry.stopCallCount, 1)
        XCTAssertEqual(publications.statuses.filter { $0.audioTerminalReason == .audioEncodeError }.count, 1)
        let manifestValue = await self.catalogEntries(for: harness.storage).first?.manifest
        let manifest = try XCTUnwrap(manifestValue)
        XCTAssertEqual(manifest.duration, 42)
        await self.drain(until: { handle.isReleased })
    }

    func testGatedProductionEncodeErrorKeepsPendingPairUntilCleanupThenUsesFreshDeadline() async throws {
        let gate = WatchCaptureHoldGate()
        let harness = try self.makeProductionAudioHarness(terminalHandoffGate: gate)
        harness.engine.start(); await harness.engine.settled()
        let handle = try XCTUnwrap(harness.recorders.latest)
        handle.telemetry.reportedCurrentTime = 42
        let audioURL = try XCTUnwrap(handle.recorder?.url).deletingPathExtension().appendingPathExtension("m4a")
        await harness.audioProbe.setDuration(nil, forPath: audioURL.path)

        handle.recorder?.fireEncodeError()
        await self.waitForGate(gate)
        await harness.retentionClock.advance(by: .seconds(60))
        XCTAssertNotNil(handle.recorder)
        XCTAssertNotNil(handle.forwarder)
        XCTAssertEqual(handle.telemetry.stopCallCount, 0)

        await gate.open()
        await self.drain(until: { harness.deliveries.count >= 1 })
        await harness.engine.settled()
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.terminalReason, .audioEncodeError)
        XCTAssertEqual(handle.telemetry.stopCallCount, 1)
        XCTAssertEqual(handle.telemetry.reportedCurrentTime, 42)
        let manifestValue = await self.catalogEntries(for: harness.storage).first?.manifest
        let manifest = try XCTUnwrap(manifestValue)
        XCTAssertEqual(manifest.duration, 42)
        await self.drain(until: { harness.retentionClock.pendingSleeperCount == 1 })
        await harness.retentionClock.advance(by: .milliseconds(4_999))
        XCTAssertFalse(handle.isReleased)
        await harness.retentionClock.advance(by: .milliseconds(1))
        await self.drain(until: { handle.isReleased })
    }

    func testDelayedFormerSessionFinishDoesNotAffectNewOwnerSession() async throws {
        let harness = try self.makeProductionAudioHarness()
        harness.engine.start(); await harness.engine.settled()
        let former = try XCTUnwrap(harness.recorders.latest)
        harness.engine.stop(); await harness.engine.settled()
        harness.engine.start(); await harness.engine.settled()
        let successor = try XCTUnwrap(harness.recorders.latest)
        try await self.assertDelayedFormerSessionCallbackIsInert(
            in: harness,
            former: former,
            successor: successor,
            deliver: { $0.recorder?.fireFinish(successfully: false) }
        )
    }

    func testDelayedFormerSessionEncodeErrorDoesNotAffectNewOwnerSession() async throws {
        let harness = try self.makeProductionAudioHarness()
        harness.engine.start(); await harness.engine.settled()
        let former = try XCTUnwrap(harness.recorders.latest)
        harness.engine.stop(); await harness.engine.settled()
        harness.engine.start(); await harness.engine.settled()
        let successor = try XCTUnwrap(harness.recorders.latest)
        try await self.assertDelayedFormerSessionCallbackIsInert(
            in: harness,
            former: former,
            successor: successor,
            deliver: { $0.recorder?.fireEncodeError() }
        )
    }

    func testSynchronousDuplicateFinishDuringTerminalStopIsIdempotent() async throws {
        let harness = try self.makeProductionAudioHarness()
        harness.engine.start(); await harness.engine.settled()
        let handle = try XCTUnwrap(harness.recorders.latest)
        handle.recorder?.stopCallback = .unsuccessfulFinish
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        let deliveriesBefore = harness.deliveries.count

        handle.recorder?.fireFinish(successfully: false)
        await self.drain(until: { harness.deliveries.count >= deliveriesBefore + 2 })
        await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.terminalReason, .audioFinishUnsuccessful)
        XCTAssertEqual(handle.telemetry.stopCallCount, 1)
        XCTAssertEqual(publications.statuses.filter { $0.audioTerminalReason == .audioFinishUnsuccessful }.count, 1)
        await self.drain(until: { handle.isReleased })
    }

    func testDelayedRolloverPredecessorFinishCannotTerminalizeSuccessor() async throws {
        let harness = try self.makeProductionAudioHarness()
        let pair = try await self.rolloverProductionRecorderPair(in: harness)
        try await self.assertDelayedRolloverPredecessorCallbackIsInert(
            in: harness,
            pair: pair,
            deliver: { $0.recorder?.fireFinish(successfully: false) }
        )
    }

    func testDelayedRolloverPredecessorEncodeErrorCannotTerminalizeSuccessor() async throws {
        let harness = try self.makeProductionAudioHarness()
        let pair = try await self.rolloverProductionRecorderPair(in: harness)
        try await self.assertDelayedRolloverPredecessorCallbackIsInert(
            in: harness,
            pair: pair,
            deliver: { $0.recorder?.fireEncodeError() }
        )
    }

    func testAdmittedPreRolloverTerminalIsRejectedAtExecutionForSuccessorEnrollment() async throws {
        let harness = try self.makeProductionAudioHarness(synchronousTerminalHandoff: true)
        harness.engine.start()
        await harness.engine.settled()
        let predecessor = try XCTUnwrap(harness.recorders.latest)
        let predecessorSource = try XCTUnwrap(predecessor.forwarder).source
        let snapshot = ProductionRolloverSnapshotProbe()

        harness.engine.onPresentationChanged = { _ in
            Task { @MainActor in
                guard harness.recorders.count == 2, snapshot.value == nil else { return }
                do {
                let successor = try XCTUnwrap(harness.recorders.latest)
                let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
                snapshot.value = ProductionRolloverSnapshot(
                    record: try XCTUnwrap(recordValue),
                    storageInventory: try self.storageInventory(in: harness.storage),
                    presentation: harness.engine.ownerPresentation,
                    successor: successor,
                    successorSource: try XCTUnwrap(successor.forwarder).source,
                    successorTelemetry: successor.telemetry.snapshot,
                    predecessorTelemetry: predecessor.telemetry.snapshot
                )
                harness.engine.onPublishStatus = { snapshot.publications.statuses.append($0) }
                harness.engine.onPresentationChanged = { snapshot.publications.presentations.append($0) }
                } catch {
                    snapshot.error = error
                }
            }
        }

        // Both submissions happen in one MainActor turn. The synchronous adapter
        // handoff admits B's terminal while B is current, but the serializer pump
        // executes the already-queued rollover first.
        harness.clock.advance(by: 1)
        harness.engine.lifecycleSerializer.submit(.rollover)
        predecessor.recorder?.fireFinish(successfully: false)
        await self.drain(until: { snapshot.value != nil || snapshot.error != nil })
        await harness.engine.settled()

        XCTAssertNil(snapshot.error)
        let before = try XCTUnwrap(snapshot.value)
        XCTAssertEqual(predecessorSource.sessionID, before.successorSource.sessionID)
        XCTAssertNotNil(predecessorSource.enrollment)
        XCTAssertNotNil(before.successorSource.enrollment)
        XCTAssertNotEqual(predecessorSource.enrollment, before.successorSource.enrollment)
        XCTAssertEqual(predecessor.telemetry.stopCallCount, 1)
        XCTAssertEqual(harness.deliveries.count, 1)

        // A duplicate releases B from retired ownership. It has the same stale
        // enrollment and therefore remains inert at execution time.
        predecessor.recorder?.fireFinish(successfully: false)
        await self.drain(until: { predecessor.isReleased })
        await harness.engine.settled()

        let afterValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let after = try XCTUnwrap(afterValue)
        let storageInventoryAfter = try self.storageInventory(in: harness.storage)
        XCTAssertEqual(after, before.record)
        XCTAssertEqual(storageInventoryAfter, before.storageInventory)
        XCTAssertEqual(harness.engine.ownerPresentation, before.presentation)
        XCTAssertTrue(snapshot.publications.statuses.isEmpty)
        XCTAssertTrue(snapshot.publications.presentations.isEmpty)
        XCTAssertEqual(before.successor.telemetry.snapshot, before.successorTelemetry)
        XCTAssertTrue(before.successor.telemetry.isRecording)
        XCTAssertEqual(before.successor.telemetry.stopCallCount, 0)
        XCTAssertEqual(predecessor.telemetry.stopCallCount, before.predecessorTelemetry.stopCallCount)
        XCTAssertEqual(predecessor.telemetry.recordCallCount, before.predecessorTelemetry.recordCallCount)
        XCTAssertEqual(predecessor.telemetry.reportedCurrentTime, before.predecessorTelemetry.reportedCurrentTime)
        XCTAssertEqual(predecessor.telemetry.isRecording, before.predecessorTelemetry.isRecording)
        XCTAssertEqual(
            predecessor.telemetry.deliveredCallbackCount,
            before.predecessorTelemetry.deliveredCallbackCount + 1
        )
    }

    func testCurrentRolloverSuccessorFinishIsAuthoritativeOnce() async throws {
        let harness = try self.makeProductionAudioHarness()
        let pair = try await self.rolloverProductionRecorderPair(in: harness)
        pair.successor.recorder?.stopCallback = .unsuccessfulFinish
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        let deliveriesBefore = harness.deliveries.count
        pair.successor.recorder?.fireFinish(successfully: false)
        await self.drain(until: { harness.deliveries.count >= deliveriesBefore + 2 })
        await harness.engine.settled()
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.terminalReason, .audioFinishUnsuccessful)
        XCTAssertEqual(pair.successor.telemetry.stopCallCount, 1)
        XCTAssertEqual(publications.statuses.filter { $0.audioTerminalReason == .audioFinishUnsuccessful }.count, 1)
        await self.drain(until: { pair.successor.isReleased })
    }

    func testCurrentRolloverSuccessorEncodeErrorIsAuthoritativeOnce() async throws {
        let harness = try self.makeProductionAudioHarness()
        let pair = try await self.rolloverProductionRecorderPair(in: harness)
        pair.successor.recorder?.stopCallback = .unsuccessfulFinish
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        let deliveriesBefore = harness.deliveries.count
        pair.successor.recorder?.fireEncodeError()
        await self.drain(until: { harness.deliveries.count >= deliveriesBefore + 2 })
        await harness.engine.settled()
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.terminalReason, .audioEncodeError)
        XCTAssertEqual(pair.successor.telemetry.stopCallCount, 1)
        XCTAssertEqual(publications.statuses.filter { $0.audioTerminalReason == .audioEncodeError }.count, 1)
        await self.drain(until: { pair.successor.isReleased })
    }

    func testClaimedCurrentCallbackIsCleanedBeforeGatedDeliveryWithoutAffectingSuccessor() async throws {
        let gate = WatchCaptureHoldGate()
        let harness = try self.makeProductionAudioHarness(terminalHandoffGate: gate)
        harness.engine.start(); await harness.engine.settled()
        let predecessor = try XCTUnwrap(harness.recorders.latest)
        predecessor.recorder?.fireFinish(successfully: false)
        await self.waitForGate(gate)
        harness.clock.advance(by: 1)
        harness.engine.lifecycleSerializer.submit(.rollover)
        await self.drain(until: { harness.recorders.count == 2 })
        await harness.engine.settled()
        let successor = try XCTUnwrap(harness.recorders.latest)
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        harness.engine.onPresentationChanged = { publications.presentations.append($0) }
        await gate.open()
        await self.drain(until: { harness.deliveries.count >= 1 })
        await harness.engine.settled()
        predecessor.recorder?.fireFinish(successfully: false)
        await self.drain(until: { harness.deliveries.count >= 2 })
        await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(predecessor.telemetry.stopCallCount, 1)
        XCTAssertEqual(successor.telemetry.stopCallCount, 0)
        XCTAssertEqual(record.state, .active)
        XCTAssertNil(record.terminalReason)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertTrue(publications.statuses.isEmpty)
        XCTAssertTrue(publications.presentations.isEmpty)
        await self.drain(until: { predecessor.isReleased })
    }

    func testCurrentSuccessorCallbackRemainsServiceableAfterPriorPendingDrain() async throws {
        let gate = WatchCaptureHoldGate()
        let harness = try self.makeProductionAudioHarness(terminalHandoffGate: gate)
        harness.engine.start(); await harness.engine.settled()
        let predecessor = try XCTUnwrap(harness.recorders.latest)
        predecessor.recorder?.fireFinish(successfully: false)
        await self.waitForGate(gate)
        harness.clock.advance(by: 1)
        harness.engine.lifecycleSerializer.submit(.rollover)
        await self.drain(until: { harness.recorders.count == 2 })
        await harness.engine.settled()
        let successor = try XCTUnwrap(harness.recorders.latest)
        await gate.open()
        await self.drain(until: { harness.deliveries.count >= 1 })
        await harness.engine.settled()
        predecessor.recorder?.fireFinish(successfully: false)
        await self.drain(until: { harness.deliveries.count >= 2 })
        await harness.engine.settled()
        await self.drain(until: { predecessor.isReleased })

        successor.recorder?.stopCallback = .unsuccessfulFinish
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        let deliveriesBefore = harness.deliveries.count
        successor.recorder?.fireFinish(successfully: false)
        await self.drain(until: { harness.deliveries.count >= deliveriesBefore + 2 })
        await harness.engine.settled()
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(successor.telemetry.stopCallCount, 1)
        XCTAssertEqual(record.terminalReason, .audioFinishUnsuccessful)
        XCTAssertEqual(publications.statuses.filter { $0.audioTerminalReason == .audioFinishUnsuccessful }.count, 1)
        await self.drain(until: { successor.isReleased })
    }

    func testTerminalWithNoRunningOrMismatchedSourceIsNoOp() async throws {
        let idle = try self.makeHarness(locationAuthorization: .denied)
        idle.recorder.eventSink?.audioRecorderEncodeError(
            nil,
            source: WatchCaptureSourceToken(sessionID: "missing")
        )
        await idle.engine.settled()
        let idleRecord = try await idle.storageActor.readSessionRecord(transactionClass: .captureSafety)
        XCTAssertNil(idleRecord)
        XCTAssertFalse(idle.engine.ownerPresentation.isSessionRunning)

        let active = try self.makeHarness(locationAuthorization: .denied)
        active.engine.start(); await active.engine.settled()
        active.recorder.eventSink?.audioRecorderEncodeError(
            nil,
            source: WatchCaptureSourceToken(sessionID: "mismatched")
        )
        await active.engine.settled()

        XCTAssertTrue(active.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(active.recorder.stopCallCount, 0)
    }

    func testReentrantStopAtStoppingRemovesQueuedSuccessorStart() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.engine.start(); await harness.engine.settled()
        let firstIDValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let firstID = try XCTUnwrap(firstIDValue).sessionID
        harness.engine.onPublishStatus = self.oneShotStatusAction(phase: .stopping, occurrence: 1) {
            harness.engine.stop()
        }

        harness.engine.stop()
        harness.engine.start()
        await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.sessionID, firstID)
        XCTAssertEqual(record.terminalReason, .ownerStopped)
        XCTAssertEqual(harness.recorder.startURLs.count, 1)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
    }

    func testReentrantStartAtStoppingBeginsOneFreshSession() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.engine.start(); await harness.engine.settled()
        let firstIDValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let firstID = try XCTUnwrap(firstIDValue).sessionID
        harness.engine.onPublishStatus = self.oneShotStatusAction(phase: .stopping, occurrence: 1) {
            harness.engine.start()
        }

        harness.engine.stop()
        await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertNotEqual(record.sessionID, firstID)
        XCTAssertEqual(record.state, .active)
        XCTAssertEqual(harness.recorder.startURLs.count, 2)
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
    }


    func testRolloverKeepsSessionIdentityAcrossSuccessor() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        let sessionIDValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(sessionIDValue).sessionID
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })

        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.sessionID, sessionID)
        XCTAssertEqual(record.state, .active)
        let manifests = await self.catalogEntries(for: harness.storage).map(\.manifest)
        XCTAssertEqual(Set(manifests.map(\.id)).count, 2)
    }

    func testPriorSegmentBoundTerminalDoesNotClaimRolloverSuccessor() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        let priorSource = try XCTUnwrap(harness.recorder.startSources.first)
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })

        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()
        let successorSource = try XCTUnwrap(harness.recorder.startSources.last)
        XCTAssertEqual(priorSource.sessionID, successorSource.sessionID)
        XCTAssertNotNil(priorSource.enrollment)
        XCTAssertNotNil(successorSource.enrollment)
        XCTAssertNotEqual(priorSource.enrollment, successorSource.enrollment)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        let stopsBeforeTerminal = harness.recorder.stopCallCount

        harness.recorder.eventSink?.audioRecorderEncodeError(nil, source: priorSource)
        harness.recorder.eventSink?.audioRecorderEncodeError(nil, source: priorSource)
        await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.state, .active)
        XCTAssertNil(record.terminalReason)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.recorder.stopCallCount, stopsBeforeTerminal)
    }

    func testOnceRecorderStopFailureStillCompletesOwnerStopCleanup() async throws {
        let handoffs = AudioSessionNotificationHandoffProbe()
        let harness = try self.makeHarness(
            locationAuthorization: .authorized,
            audioSessionNotificationHandoff: { handoffs.capture($0) }
        )
        harness.recorder.stopErrorOnce = NSError(domain: "WatchCaptureTests.recorder", code: 2)
        harness.engine.onPublishStatus = self.oneShotStatusAction(
            phase: .observing,
            occurrence: 1,
            when: { harness.recorder.startURLs.count == 1 }
        ) {
            harness.engine.stop()
        }

        harness.engine.start(); await harness.engine.settled()

        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.terminalReason, .ownerStopped)
        XCTAssertEqual(record.terminalDisposition, .ownerStopped)
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)

        harness.notificationCenter.post(name: AVAudioSession.mediaServicesWereLostNotification, object: nil)
        XCTAssertEqual(handoffs.pendingCount, 0)
        handoffs.releaseAll()
        await self.advanceCancelledSleepers(in: harness.clock)
        await harness.engine.settled()
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        XCTAssertEqual(harness.recorder.startURLs.count, 1)
    }

    func testStopAtFinalStartStatusPublicationConvergesLiveResources() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.engine.onPublishStatus = self.oneShotStatusAction(
            phase: .observing,
            occurrence: 1,
            when: { harness.recorder.startURLs.count == 1 }
        ) {
            harness.engine.stop()
        }

        harness.engine.start(); await harness.engine.settled()

        try await self.assertOwnerStoppedTerminal(in: harness, recorderStops: 1)
    }

    func testStopAtFinalStartPresentationConvergesLiveResources() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        // The first active presentation is emitted only after the start tail has
        // installed observers and scheduled its tasks; enrollment is not active.
        harness.engine.onPresentationChanged = self.oneShotPresentationAction(
            occurrence: 1,
            when: { $0.status == .active && $0.isSessionRunning && harness.recorder.startURLs.count == 1 }
        ) {
            harness.engine.stop()
        }

        harness.engine.start(); await harness.engine.settled()

        try await self.assertOwnerStoppedTerminal(in: harness, recorderStops: 1)
    }

    func testStopAtSuccessorStatusPublicationConvergesLiveResources() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.engine.start(); await harness.engine.settled()
        harness.engine.onPublishStatus = self.oneShotStatusAction(
            phase: .observing,
            occurrence: 1,
            when: { harness.recorder.startURLs.count == 2 }
        ) {
            harness.engine.stop()
        }

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()

        try await self.assertOwnerStoppedTerminal(in: harness, recorderStops: 2)
    }

    func testStopAtSuccessorPresentationConvergesLiveResources() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.engine.start(); await harness.engine.settled()
        harness.engine.onPresentationChanged = self.oneShotPresentationAction(
            occurrence: 1,
            when: { $0.status == .active && $0.isSessionRunning && harness.recorder.startURLs.count == 2 }
        ) {
            harness.engine.stop()
        }

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()

        try await self.assertOwnerStoppedTerminal(in: harness, recorderStops: 2)
    }

    func testNewStartAfterStopBeginsFreshSession() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.engine.start(); await harness.engine.settled()
        let firstValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let first = try XCTUnwrap(firstValue)

        harness.engine.stop()
        harness.engine.start()
        await harness.engine.settled()

        let currentValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let current = try XCTUnwrap(currentValue)
        XCTAssertNotEqual(current.sessionID, first.sessionID)
        XCTAssertEqual(current.state, .active)
        XCTAssertEqual(harness.recorder.startURLs.count, 2)
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        let history = harness.storageActor
        guard case let .available(entries) = await history.readSessionHistory(asOf: harness.clock.now()) else {
            return XCTFail("history unreadable")
        }
        XCTAssertEqual(entries.first { $0.sessionID == first.sessionID }?.terminalReason, .ownerStopped)
        XCTAssertEqual(entries.filter { $0.sessionID == current.sessionID }.count, 1)
    }

    func testOverlappingStartsAtPermissionGateBeginExactlyOneCapture() async throws {
        let harness = try self.makeHarness(
            microphonePermission: .notDetermined,
            locationAuthorization: .authorized
        )
        let gate = WatchCaptureHoldGate()
        harness.recorder.requestPermissionGate = gate
        harness.recorder.requestPermissionResult = .granted

        harness.engine.start()
        await self.waitForGate(gate)
        harness.engine.start()
        harness.recorder.requestPermissionGate = nil
        await gate.release()
        await harness.engine.settled()

        let currentValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let current = try XCTUnwrap(currentValue)
        XCTAssertEqual(current.state, .active)
        XCTAssertEqual(harness.recorder.startURLs.count, 1)
        XCTAssertEqual(harness.locationProvider.startCallCount, 1)
        let manifests = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(manifests.count, 1)
        let history = harness.storageActor
        let resumedHistoryCounter = await history.readSessionHistoryCounter()
        XCTAssertEqual(resumedHistoryCounter?.lifetimeSessionsStarted, 1)
        guard case let .available(entries) = await history.readSessionHistory(asOf: harness.clock.now()) else {
            return XCTFail("history unreadable")
        }
        XCTAssertEqual(entries.filter { $0.sessionID == current.sessionID }.count, 1)
    }


    func testPermissionGateSuspendsAndSupersededStartTerminalizesMintedSession() async throws {
        let harness = try self.makeHarness(
            microphonePermission: .notDetermined,
            locationAuthorization: .authorized
        )
        let gate = WatchCaptureHoldGate()
        harness.recorder.requestPermissionGate = gate
        harness.recorder.requestPermissionResult = .granted

        harness.engine.start()
        await self.waitForGate(gate)
        let permissionWaiting = await gate.waiting()
        XCTAssertTrue(permissionWaiting)

        harness.engine.stop()
        await gate.release()
        await harness.engine.settled()

        let abandonedValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let abandoned = try XCTUnwrap(abandonedValue)
        XCTAssertEqual(abandoned.terminalReason, .ownerStopped)
        XCTAssertEqual(abandoned.terminalDisposition, .ownerStopped)
        XCTAssertNotNil(abandoned.terminalAt)
        XCTAssertEqual(harness.recorder.startURLs.count, 0)
        XCTAssertFalse(harness.audioSession.setActiveCalls.contains(true))
        XCTAssertEqual(harness.locationProvider.startCallCount, 0)
        XCTAssertNil(harness.engine.ownerPresentation.startRefusalReason)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)

        harness.recorder.requestPermissionGate = nil
        harness.engine.start()
        await harness.engine.settled()
        let freshValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let fresh = try XCTUnwrap(freshValue)
        XCTAssertNotEqual(fresh.sessionID, abandoned.sessionID)
        XCTAssertEqual(fresh.state, .active)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
    }















    func testStaleReconcileMaintenanceDoesNotRepublishAfterNewerStart() async throws {
        try await self.assertStaleReconcileMaintenancePublicationIsSuppressed(
            rewriteFails: false,
            partialCatalog: false
        )
    }

    func testStaleReconcileMaintenanceRewriteFailureDoesNotRepublishAfterNewerStart() async throws {
        try await self.assertStaleReconcileMaintenancePublicationIsSuppressed(
            rewriteFails: true,
            partialCatalog: false
        )
    }

    func testStaleReconcileMaintenancePartialCatalogDoesNotRepublishAfterNewerStart() async throws {
        try await self.assertStaleReconcileMaintenancePublicationIsSuppressed(
            rewriteFails: false,
            partialCatalog: true
        )
    }

    func testStartAdmittedDuringReadinessSuppressesStaleMaintenancePublication() async throws {
        try await self.assertStaleReconcileMaintenancePublicationIsSuppressed(
            rewriteFails: false,
            partialCatalog: false,
            startAdmittedDuringReadiness: true
        )
    }

    func testReadinessHoldAcknowledgesStartAndCancelsPendingStartSynchronously() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let sink = WatchSignpostTestSink()
        let harness = try self.makeHarness(
            locationAuthorization: .authorized,
            fileWriter: writer,
            signposter: WatchSignposter(sink: sink)
        )
        let prior = WatchCaptureSessionRecord(
            sessionID: "reconcile-prior",
            startedAt: harness.clock.now().addingTimeInterval(-30),
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil
        )
        try await harness.storageActor.writeSessionRecord(prior, transactionClass: .captureSafety)
        let gate = WatchCaptureHoldGate()
        writer.atomicReplaceGateURL = harness.storage.paths.sessionHistoryURL()
        writer.atomicReplaceGate = gate

        harness.engine.reconcileOnLaunch()
        await self.waitForGate(gate)
        XCTAssertEqual(sink.openBoundaries, [.reconciliationReadiness])
        harness.engine.start()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .enrolling)
        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
        XCTAssertEqual(harness.locationProvider.startCallCount, 0)
        XCTAssertTrue(harness.audioSession.setActiveCalls.isEmpty)
        harness.engine.stop()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
        XCTAssertTrue(harness.recorder.startURLs.isEmpty)

        writer.atomicReplaceGateURL = nil
        writer.atomicReplaceGate = nil
        await gate.release()
        await harness.engine.settled()

        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
        XCTAssertEqual(harness.locationProvider.startCallCount, 0)
        XCTAssertTrue(harness.audioSession.setActiveCalls.isEmpty)
        XCTAssertEqual(sink.openInvocationCount, 0)
    }

    func testReadinessHeldStartStopStartRunsOnlyNewestStart() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let prior = WatchCaptureSessionRecord(
            sessionID: "reconcile-prior",
            startedAt: harness.clock.now().addingTimeInterval(-30),
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil
        )
        try await harness.storageActor.writeSessionRecord(prior, transactionClass: .captureSafety)
        let gate = WatchCaptureHoldGate()
        writer.atomicReplaceGateURL = harness.storage.paths.sessionHistoryURL()
        writer.atomicReplaceGate = gate

        harness.engine.reconcileOnLaunch()
        await self.waitForGate(gate)
        harness.engine.start()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .enrolling)
        harness.engine.stop()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
        harness.engine.start()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .enrolling)

        writer.atomicReplaceGateURL = nil
        writer.atomicReplaceGate = nil
        await gate.release()
        await harness.engine.settled()

        XCTAssertEqual(harness.recorder.startURLs.count, 1)
        let currentValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let current = try XCTUnwrap(currentValue)
        XCTAssertNotEqual(current.sessionID, prior.sessionID)
        XCTAssertEqual(current.state, .active)
        let counter = await harness.storageActor.readSessionHistoryCounter()
        XCTAssertEqual(counter?.lifetimeSessionsStarted, 1)
    }

    func testLaunchReconciliationForwardsTriggerToRelayDrainInterval() async throws {
        let sink = WatchSignpostTestSink()
        let signposter = WatchSignposter(sink: sink)
        let harness = try self.makeHarness(signposter: signposter)
        let session = MockWatchConnectivitySession()
        let sender = WatchRelaySender(
            paths: harness.storage.paths,
            storageActor: harness.storageActor,
            session: session,
            signposter: signposter
        )
        session.activate()
        harness.engine.onRelayDrainRequested = { trigger in
            Task { @MainActor in
                await sender.requestDrain(trigger: trigger)
            }
        }

        harness.engine.reconcileOnLaunch()
        await harness.engine.settled()

        await self.drain(until: {
            sink.events.contains {
                $0.kind == .end && $0.boundary == .relayDrain && $0.fields.trigger == .launchReconciliation
            }
        })
        XCTAssertTrue(sink.events.contains {
            $0.kind == .end && $0.boundary == .relayDrain && $0.fields.trigger == .launchReconciliation
        })
    }

    func testLaunchMaintenanceHealthyPathSignpostsCachedRelayCountRefresh() async throws {
        let sink = WatchSignpostTestSink()
        let signposter = WatchSignposter(sink: sink)
        let harness = try self.makeHarness(signposter: signposter)
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .finalized,
            sensors: [.audio]
        )

        harness.engine.reconcileOnLaunch()
        await harness.engine.settled()

        XCTAssertEqual(harness.engine.ownerPresentation.queuedCount, 1)
        XCTAssertTrue(sink.events.contains {
            $0.kind == .end && $0.boundary == .relayCountRefresh && $0.fields.result == .cached
        })
    }

    func testLaunchMaintenanceDoesNotUnconditionallyScanTwice() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(fileWriter: writer)
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .finalized,
            sensors: [.audio]
        )
        let before = writer.currentContentsCallCount
        _ = await harness.storageActor.scanCatalog(transactionClass: .maintenance)
        let callsPerScan = writer.currentContentsCallCount - before
        writer.failContents(atOrdinal: writer.currentContentsCallCount + (2 * callsPerScan) + 1)

        harness.engine.reconcileOnLaunch()
        await harness.engine.settled()

        XCTAssertEqual(harness.engine.ownerPresentation.queuedCount, 1)
    }

    func testSegmentFinalizationForwardsTriggerToRelayDrainInterval() async throws {
        let sink = WatchSignpostTestSink()
        let signposter = WatchSignposter(sink: sink)
        let harness = try self.makeHarness(signposter: signposter)
        let session = MockWatchConnectivitySession()
        let sender = WatchRelaySender(
            paths: harness.storage.paths,
            storageActor: harness.storageActor,
            session: session,
            signposter: signposter
        )
        session.activate()
        harness.engine.onRelayDrainRequested = { trigger in
            Task { @MainActor in
                await sender.requestDrain(trigger: trigger)
            }
        }

        harness.engine.start()
        await harness.engine.settled()
        harness.engine.stop()
        await harness.engine.settled()

        await self.drain(until: {
            sink.events.contains {
                $0.kind == .end && $0.boundary == .relayDrain && $0.fields.trigger == .segmentFinalization
            }
        })
        XCTAssertTrue(sink.events.contains {
            $0.kind == .end && $0.boundary == .relayDrain && $0.fields.trigger == .segmentFinalization
        })
    }


    func testReverseDetectedClaimAndOwnerStopKeepTheirFirstTerminalFacts() async throws {
        let detected = try self.makeHarness(locationAuthorization: .authorized)
        detected.engine.start(); await detected.engine.settled()
        let detectedSource = try XCTUnwrap(detected.recorder.startSources.last)
        detected.recorder.eventSink?.audioRecorderEncodeError(nil, source: detectedSource)
        detected.recorder.eventSink?.audioRecorderDidFinish(successfully: false, source: detectedSource)
        await detected.engine.settled()

        let detectedRecordValue = try await detected.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let detectedRecord = try XCTUnwrap(detectedRecordValue)
        XCTAssertEqual(detectedRecord.terminalReason, .audioEncodeError)
        XCTAssertEqual(detectedRecord.terminalDisposition, .detectedStoppedItself)
        XCTAssertNotNil(detectedRecord.terminalAt)
        XCTAssertEqual(detected.recorder.stopCallCount, 1)

        let owner = try self.makeHarness(locationAuthorization: .authorized)
        owner.engine.start(); await owner.engine.settled()
        owner.engine.stop()
        let ownerSource = try XCTUnwrap(owner.recorder.startSources.last)
        owner.recorder.eventSink?.audioRecorderDidFinish(successfully: false, source: ownerSource)
        await owner.engine.settled()

        let ownerRecordValue = try await owner.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let ownerRecord = try XCTUnwrap(ownerRecordValue)
        XCTAssertEqual(ownerRecord.terminalReason, .ownerStopped)
        XCTAssertEqual(ownerRecord.terminalDisposition, .ownerStopped)
        XCTAssertNotNil(ownerRecord.terminalAt)
        XCTAssertEqual(owner.recorder.stopCallCount, 1)
    }

    func testTerminalizeContinuesCleanupWhenRecorderStopThrows() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        harness.engine.start(); await harness.engine.settled()
        harness.recorder.stopError = NSError(domain: "WatchCaptureTests.recorder", code: 1)

        harness.engine.stop()
        await harness.engine.settled()

        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        XCTAssertEqual(harness.audioSession.setActiveCalls.last, false)
        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
    }

    func testTerminalDurabilityAttemptsBothStoresIndependently() async throws {
        let sessionOnly = FailingWatchFileWriter(failAppend: false)
        let first = try self.makeHarness(locationAuthorization: .denied, fileWriter: sessionOnly)
        first.engine.start(); await first.engine.settled()
        sessionOnly.failNextAtomicReplace(at: first.storage.rootURL.appendingPathComponent(WatchCaptureStoragePaths.sessionRecordFileName))
        first.engine.stop(); await first.engine.settled()

        let firstHistoryURL = first.storage.rootURL.appendingPathComponent(
            WatchCaptureStorageActor.historyFileName,
            isDirectory: false
        )
        XCTAssertTrue(sessionOnly.atomicReplaceURLs.contains(firstHistoryURL))
        XCTAssertEqual(first.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
        let repairedEngine = WatchCaptureEngine(
            audioRecorder: first.recorder,
            audioSession: first.audioSession,
            locationProvider: first.locationProvider,
            paths: first.storage.paths,
            storageActor: first.storageActor,
            clock: first.clock,
            notificationCenter: first.notificationCenter
        )
        repairedEngine.reconcileOnLaunch(); await repairedEngine.settled()
        let repairedValue = try await first.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let repaired = try XCTUnwrap(repairedValue)
        XCTAssertEqual(repaired.state, .terminal)
        XCTAssertEqual(repaired.terminalReason, .ownerStopped)

        let historyMerge = FailingWatchFileWriter(failAppend: false)
        let merged = try self.makeHarness(locationAuthorization: .denied, fileWriter: historyMerge)
        merged.engine.start(); await merged.engine.settled()
        let mergedHistoryURL = merged.storage.rootURL.appendingPathComponent(
            WatchCaptureStorageActor.historyFileName,
            isDirectory: false
        )
        // Fail the stop's first history write, whatever the start wrote before it.
        let mergedStartWrites = historyMerge.atomicReplaceURLs.filter { $0 == mergedHistoryURL }.count
        historyMerge.failAtomicReplace(at: mergedHistoryURL, ordinal: mergedStartWrites + 1)
        merged.engine.stop(); await merged.engine.settled()
        let mergedTerminalValue = try await merged.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let mergedTerminal = try XCTUnwrap(mergedTerminalValue)
        let mergedHistory = merged.storageActor
        let mergedEntryValue = await mergedHistory.sessionHistoryEntry(
            sessionID: mergedTerminal.sessionID,
            asOf: merged.clock.now(),
            transactionClass: .captureSafety
        )
        let mergedEntry = try XCTUnwrap(mergedEntryValue)
        XCTAssertEqual(mergedEntry.terminalReason, mergedTerminal.terminalReason)
        XCTAssertEqual(mergedEntry.terminalDisposition, mergedTerminal.terminalDisposition)
        XCTAssertEqual(mergedEntry.terminalAt, mergedTerminal.terminalAt)

        let historyOnly = FailingWatchFileWriter(failAppend: false)
        let second = try self.makeHarness(locationAuthorization: .denied, fileWriter: historyOnly)
        second.engine.start(); await second.engine.settled()
        let secondHistoryURL = second.storage.rootURL.appendingPathComponent(
            WatchCaptureStorageActor.historyFileName,
            isDirectory: false
        )
        let secondStartWrites = historyOnly.atomicReplaceURLs.filter { $0 == secondHistoryURL }.count
        historyOnly.failAtomicReplace(at: secondHistoryURL, ordinal: secondStartWrites + 1)
        historyOnly.failAtomicReplace(at: secondHistoryURL, ordinal: secondStartWrites + 2)
        second.engine.stop(); await second.engine.settled()

        let terminalValue = try await second.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let terminal = try XCTUnwrap(terminalValue)
        XCTAssertEqual(terminal.terminalReason, .ownerStopped)
        XCTAssertEqual(terminal.terminalDisposition, .ownerStopped)
        XCTAssertNotNil(terminal.terminalAt)
        XCTAssertEqual(second.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
        let historyRepairedEngine = WatchCaptureEngine(
            audioRecorder: second.recorder,
            audioSession: second.audioSession,
            locationProvider: second.locationProvider,
            paths: second.storage.paths,
            storageActor: second.storageActor,
            clock: second.clock,
            notificationCenter: second.notificationCenter
        )
        historyRepairedEngine.reconcileOnLaunch(); await historyRepairedEngine.settled()
        let repairedHistory = second.storageActor
        let repairedEntryValue = await repairedHistory.sessionHistoryEntry(
            sessionID: terminal.sessionID,
            asOf: second.clock.now(),
            transactionClass: .captureSafety
        )
        let repairedEntry = try XCTUnwrap(repairedEntryValue)
        XCTAssertEqual(repairedEntry.terminalReason, terminal.terminalReason)
        XCTAssertEqual(repairedEntry.terminalDisposition, terminal.terminalDisposition)
        XCTAssertEqual(repairedEntry.terminalAt, terminal.terminalAt)

        historyRepairedEngine.reconcileOnLaunch(); await historyRepairedEngine.settled()
        let repairedAgainValue = await repairedHistory.sessionHistoryEntry(
            sessionID: terminal.sessionID,
            asOf: second.clock.now(),
            transactionClass: .captureSafety
        )
        let repairedAgain = try XCTUnwrap(repairedAgainValue)
        XCTAssertEqual(repairedAgain, repairedEntry)

        let both = FailingWatchFileWriter(failAppend: false)
        let third = try self.makeHarness(locationAuthorization: .denied, fileWriter: both)
        third.engine.start(); await third.engine.settled()
        both.failNextAtomicReplace(at: third.storage.rootURL.appendingPathComponent(WatchCaptureStoragePaths.sessionRecordFileName))
        let thirdHistoryURL = third.storage.rootURL.appendingPathComponent(
            WatchCaptureStorageActor.historyFileName,
            isDirectory: false
        )
        both.failNextAtomicReplace(at: thirdHistoryURL)
        third.engine.stop(); await third.engine.settled()

        XCTAssertFalse(third.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(third.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
        XCTAssertEqual(third.engine.ownerPresentation.terminalReason, .ownerStopped)
        XCTAssertEqual(third.engine.ownerPresentation.terminalDisposition, .ownerStopped)
    }

    func testRolloverEnsureDirectoryFailureTerminalizesWithoutSuccessor() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        let successor = self.successorDirectory(in: harness)
        writer.failCreateDirectory(at: successor)

        harness.clock.advance(by: 300)
        await self.drain(until: { !harness.engine.ownerPresentation.isSessionRunning })
        await harness.engine.settled()

        try await self.assertTerminalRolloverFailure(in: harness, successorStarts: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: successor.path))
        let manifests = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(manifests.filter { $0.manifest.state == .queued }.count, 1)
    }

    func testRolloverFirstManifestFailureDeletesProvenEmptySuccessor() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        let successor = self.successorDirectory(in: harness)
        writer.failWriteData(at: harness.storage.manifestURL(directory: successor), ordinal: 1)

        harness.clock.advance(by: 300)
        await self.drain(until: { !harness.engine.ownerPresentation.isSessionRunning })
        await harness.engine.settled()

        try await self.assertTerminalRolloverFailure(in: harness, successorStarts: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: successor.path))
        XCTAssertTrue(writer.removeItemURLs.contains(successor))
    }

    func testRolloverRecorderStartFailureRetainsOnlyMediaThatCannotBeProvenEmpty() async throws {
        let zeroWriter = FailingWatchFileWriter(failAppend: false)
        let zero = try self.makeHarness(locationAuthorization: .denied, fileWriter: zeroWriter)
        zero.engine.start(); await zero.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: zero.clock) >= 2 })
        let zeroSuccessor = self.successorDirectory(in: zero)
        zero.recorder.startError = NSError(domain: "WatchCaptureTests.recorder", code: 1)
        zero.clock.advance(by: 300)
        await self.drain(until: { !zero.engine.ownerPresentation.isSessionRunning })
        await zero.engine.settled()

        try await self.assertTerminalRolloverFailure(in: zero, successorStarts: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: zeroSuccessor.path))
        XCTAssertTrue(zeroWriter.removeItemURLs.contains(zeroSuccessor))

        let bytesWriter = FailingWatchFileWriter(failAppend: false)
        let bytes = try self.makeHarness(locationAuthorization: .denied, fileWriter: bytesWriter)
        bytes.engine.start(); await bytes.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: bytes.clock) >= 2 })
        let bytesSuccessor = self.successorDirectory(in: bytes)
        let bytesAudioURL = bytes.storage.audioURL(directory: bytesSuccessor)
        bytes.recorder.startError = NSError(domain: "WatchCaptureTests.recorder", code: 2)
        bytes.recorder.writesBeforeStartError = true
        bytes.clock.advance(by: 300)
        await self.drain(until: { !bytes.engine.ownerPresentation.isSessionRunning })
        await bytes.engine.settled()

        try await self.assertTerminalRolloverFailure(in: bytes, successorStarts: 1)
        XCTAssertFalse(bytesWriter.removeItemURLs.contains(bytesSuccessor))
        let byteEntries = await self.catalogEntries(for: bytes.storage)
        let retainedBytes = try XCTUnwrap(byteEntries.first {
            $0.manifest.startedAt == bytes.clock.now()
        })
        let retainedByteCount = try await bytesWriter.fileSize(at: bytes.storage.audioURL(directory: retainedBytes.directoryURL))
        XCTAssertEqual(retainedByteCount, 5)
        XCTAssertTrue(retainedBytes.manifest.sensors.contains(.audio))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bytesAudioURL.path))

        let unknownWriter = FailingWatchFileWriter(failAppend: false)
        let unknown = try self.makeHarness(locationAuthorization: .denied, fileWriter: unknownWriter)
        unknown.engine.start(); await unknown.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: unknown.clock) >= 2 })
        let unknownSuccessor = self.successorDirectory(in: unknown)
        unknown.recorder.startError = NSError(domain: "WatchCaptureTests.recorder", code: 3)
        unknownWriter.failFileSize(at: unknown.storage.audioURL(directory: unknownSuccessor))
        unknown.clock.advance(by: 300)
        await self.drain(until: { !unknown.engine.ownerPresentation.isSessionRunning })
        await unknown.engine.settled()

        try await self.assertTerminalRolloverFailure(in: unknown, successorStarts: 1)
        XCTAssertFalse(unknownWriter.removeItemURLs.contains(unknownSuccessor))
        let unknownManifestCount = await self.catalogEntries(for: unknown.storage).count
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknownSuccessor.path) || unknownManifestCount == 2)
    }

    func testRolloverPersistedManifestFailureStopsAndRetainsSuccessorMedia() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        let successor = self.successorDirectory(in: harness)
        writer.failWriteData(at: harness.storage.manifestURL(directory: successor), ordinal: 2)

        harness.clock.advance(by: 300)
        await self.drain(until: { !harness.engine.ownerPresentation.isSessionRunning })
        await harness.engine.settled()

        try await self.assertTerminalRolloverFailure(in: harness, successorStarts: 2)
        XCTAssertFalse(writer.removeItemURLs.contains(successor))
        let entries = await self.catalogEntries(for: harness.storage)
        let retained = try XCTUnwrap(entries.first {
            $0.manifest.startedAt == harness.clock.now()
        })
        let retainedByteCount = try await writer.fileSize(at: harness.storage.audioURL(directory: retained.directoryURL))
        XCTAssertEqual(retainedByteCount, 5)
        XCTAssertTrue(retained.manifest.sensors.contains(.audio))
    }

    func testInitialStartPersistedManifestFailureStopsRecorderAndRetainsMedia() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        let initialDirectory = self.initialDirectory(in: harness)
        writer.failWriteData(at: harness.storage.manifestURL(directory: initialDirectory), ordinal: 2)

        harness.engine.start()
        await harness.engine.settled()

        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        XCTAssertFalse(harness.recorder.isRecording)
        XCTAssertEqual(harness.audioSession.setActiveCalls.last, false)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.engine.ownerPresentation.startRefusalReason, .audioArmFailed)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
        let sessionRecord = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        XCTAssertNil(sessionRecord)
        let retainedValue = await self.catalogEntries(for: harness.storage).first
        let retained = try XCTUnwrap(retainedValue)
        let retainedByteCount = try await writer.fileSize(at: harness.storage.audioURL(directory: retained.directoryURL))
        XCTAssertEqual(retainedByteCount, 5)
    }


    func testStopSupersedesStartAtEveryActorBackedOpeningAwait() async throws {
        enum OpeningAwait: CaseIterable {
            case directoryPreparation
            case capturedManifest
            case locationHeader
            case carriedForwardLocationFix
            case persistedManifest

            var recorderStops: Int {
                switch self {
                case .directoryPreparation, .capturedManifest:
                    return 0
                case .locationHeader, .carriedForwardLocationFix, .persistedManifest:
                    return 1
                }
            }
        }

        for openingAwait in OpeningAwait.allCases {
            let writer = FailingWatchFileWriter(failAppend: false)
            let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
            let publications = self.capturePublications(in: harness)
            let gate = WatchCaptureHoldGate()
            let directory = self.initialDirectory(in: harness)
            let manifestURL = harness.storage.manifestURL(directory: directory)
            let locationURL = harness.storage.locationURL(directory: directory)

            if case .carriedForwardLocationFix = openingAwait {
                harness.locationProvider.emitFix(Self.fix())
                await harness.engine.settled()
            }

            switch openingAwait {
            case .directoryPreparation:
                writer.createDirectoryGateURL = directory
                writer.createDirectoryGate = gate
            case .capturedManifest:
                writer.writeDataGateURL = manifestURL
                writer.writeDataGateOrdinal = 1
                writer.writeDataGate = gate
            case .locationHeader:
                writer.writeDataGateURL = locationURL
                writer.writeDataGate = gate
            case .carriedForwardLocationFix:
                writer.appendLineGate = gate
            case .persistedManifest:
                writer.writeDataGateURL = manifestURL
                writer.writeDataGateOrdinal = 2
                writer.writeDataGate = gate
            }

            harness.engine.start()
            await self.waitForGate(gate)
            harness.engine.stop()

            writer.createDirectoryGateURL = nil
            writer.createDirectoryGate = nil
            writer.writeDataGateURL = nil
            writer.writeDataGateOrdinal = nil
            writer.writeDataGate = nil
            writer.appendLineGate = nil
            await gate.release()
            await harness.engine.settled()

            try await self.assertSupersededStartTerminal(
                in: harness,
                publications: publications,
                recorderStops: openingAwait.recorderStops,
                audioWasActivated: true
            )

            if openingAwait.recorderStops == 1 {
                let entries = await self.catalogEntries(for: harness.storage)
                XCTAssertEqual(entries.count, 1)
                let retained = try XCTUnwrap(entries.first)
                XCTAssertEqual(retained.manifest.state, .queued)
                let audioBytes = try await writer.fileSize(
                    at: harness.storage.audioURL(directory: retained.directoryURL)
                )
                XCTAssertGreaterThan(audioBytes, 0)
            }
        }
    }

    func testStopSupersedesStartAtActorBackedSessionRecordAwaits() async throws {
        enum SessionAwait: CaseIterable {
            case lifetimeCounter
            case activeSessionRecord

            var recorderStops: Int {
                switch self {
                case .lifetimeCounter:
                    return 0
                case .activeSessionRecord:
                    return 1
                }
            }

            var audioWasActivated: Bool {
                switch self {
                case .lifetimeCounter:
                    return false
                case .activeSessionRecord:
                    return true
                }
            }
        }

        for sessionAwait in SessionAwait.allCases {
            let writer = FailingWatchFileWriter(failAppend: false)
            let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
            let publications = self.capturePublications(in: harness)
            let gate = WatchCaptureHoldGate()

            switch sessionAwait {
            case .lifetimeCounter:
                writer.atomicReplaceGateURL = harness.storage.paths.sessionHistoryCounterURL()
                writer.atomicReplaceGate = gate
            case .activeSessionRecord:
                writer.atomicReplaceGateURL = harness.storage.paths.sessionRecordURL()
                writer.atomicReplaceGate = gate
            }

            harness.engine.start()
            await self.waitForGate(gate)
            harness.engine.stop()

            writer.atomicReplaceGateURL = nil
            writer.atomicReplaceGate = nil
            await gate.release()
            await harness.engine.settled()

            try await self.assertSupersededStartTerminal(
                in: harness,
                publications: publications,
                recorderStops: sessionAwait.recorderStops,
                audioWasActivated: sessionAwait.audioWasActivated
            )
        }
    }

    func testStopSupersedesRolloverAtActorBackedSuccessorOpen() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        harness.engine.start()
        await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })

        let successor = self.successorDirectory(in: harness)
        let gate = WatchCaptureHoldGate()
        writer.writeDataGateURL = harness.storage.manifestURL(directory: successor)
        writer.writeDataGateOrdinal = 2
        writer.writeDataGate = gate
        let publications = self.capturePublications(in: harness)

        harness.clock.advance(by: WatchCaptureTiming.segmentDurationSeconds)
        await self.waitForGate(gate)
        XCTAssertEqual(harness.recorder.startURLs.count, 2)
        harness.engine.stop()
        publications.statuses.removeAll()
        publications.presentations.removeAll()

        writer.writeDataGateURL = nil
        writer.writeDataGateOrdinal = nil
        writer.writeDataGate = nil
        await gate.release()
        await harness.engine.settled()

        try await self.assertOwnerStoppedTerminal(in: harness, recorderStops: 2)
        XCTAssertFalse(publications.statuses.contains { $0.phase == .observing })
        XCTAssertFalse(publications.presentations.contains { $0.status == .active && $0.isSessionRunning })
        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.filter { $0.manifest.state == .queued }.count, 2)
    }


    func testFinalizedUnsentSegmentsBecomeQueuedOnRelaunch() async throws {
        let harness = try self.makeHarness()
        _ = try await self.writeManifest(
            storage: harness.storage,
            startedAt: Date(timeIntervalSince1970: 1_713_624_000),
            state: .finalized,
            sensors: [.audio]
        )

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let manifest = try XCTUnwrap(entries.first?.manifest)
        XCTAssertEqual(manifest.state, .queued)
    }

    func testOwnerStateMappingSeparatesPendingFromAttention() async {
        XCTAssertEqual(watchSourceState(for: WatchCaptureOwnerPresentation(status: .off, queuedCount: 0)).0, .off)
        XCTAssertEqual(watchSourceState(for: WatchCaptureOwnerPresentation(status: .enrolling, queuedCount: 0)).0, .enrolling)
        XCTAssertEqual(watchSourceState(for: WatchCaptureOwnerPresentation(status: .active, queuedCount: 0)).0, .active)
        let pending = WatchCaptureOwnerPresentation(status: .off, queuedCount: 1)
        XCTAssertEqual(watchSourceState(for: pending).0, .off)
        XCTAssertNil(watchSourceState(for: pending).1)
        XCTAssertEqual(pending.headline, "saved on your watch")
        XCTAssertEqual(pending.countsLine, "1 saved on your watch")
        XCTAssertNil(pending.attentionLine)

        let attention = watchSourceState(for: WatchCaptureOwnerPresentation(status: .needsAttention(.diskFull), queuedCount: 0))
        XCTAssertEqual(attention.0, .needsAttention)
        XCTAssertEqual(attention.1, SourceAttention(message: "storage is full"))

        let attentionWithQueue = WatchCaptureOwnerPresentation(status: .needsAttention(.diskFull), queuedCount: 1)
        XCTAssertEqual(attentionWithQueue.headline, "storage is full")
        XCTAssertEqual(attentionWithQueue.countsLine, "1 saved on your watch")
        XCTAssertEqual(attentionWithQueue.attentionLine, "storage is full")
        XCTAssertEqual(watchSourceState(for: attentionWithQueue).0, .needsAttention)
    }

    func testOwnerPresentationHeadlineCountsAndLink() async {
        let active = WatchCaptureOwnerPresentation(status: .active, queuedCount: 0, isSessionRunning: true)
        XCTAssertEqual(active.headline, "on")
        XCTAssertNil(active.countsLine)
        XCTAssertNil(active.attentionLine)

        let queued = WatchCaptureOwnerPresentation(status: .off, queuedCount: 2)
        XCTAssertEqual(queued.headline, "saved on your watch")
        XCTAssertEqual(queued.countsLine, "2 saved on your watch")

        let transferring = WatchCaptureOwnerPresentation(status: .off, queuedCount: 2, transferringCount: 1)
        XCTAssertEqual(transferring.headline, "sending")
        XCTAssertEqual(transferring.countsLine, "1 sending · 2 saved on your watch")

        let confirming = WatchCaptureOwnerPresentation(status: .off, queuedCount: 0, confirmingCount: 1)
        XCTAssertEqual(confirming.headline, "confirming with your iphone")
        XCTAssertEqual(confirming.countsLine, "1 confirming with your iphone")

        let handedOff = WatchCaptureOwnerPresentation(status: .off, queuedCount: 0, handedOffCount: 1)
        XCTAssertEqual(handedOff.headline, "handed to your iphone")
        XCTAssertEqual(handedOff.countsLine, "1 handed to your iphone")

        let attention = WatchCaptureOwnerPresentation(
            status: .needsAttention(.diskFull),
            queuedCount: 1,
            transferringCount: 1,
            confirmingCount: 1,
            handedOffCount: 1
        )
        XCTAssertEqual(attention.headline, "storage is full")
        XCTAssertEqual(attention.countsLine, "1 sending · 1 saved on your watch · 1 confirming with your iphone · 1 handed to your iphone")
        XCTAssertEqual(attention.attentionLine, "storage is full")

        let off = WatchCaptureOwnerPresentation(status: .off, queuedCount: 0, isSessionRunning: false)
        XCTAssertEqual(off.headline, "off")

        XCTAssertEqual(watchLinkLine(isReachable: true), "phone link: in range")
        XCTAssertEqual(watchLinkLine(isReachable: false), "phone link: out of range")

        let renderedStrings = [
            active.headline, active.countsLine, active.attentionLine,
            queued.headline, queued.countsLine, queued.attentionLine,
            transferring.headline, transferring.countsLine, transferring.attentionLine,
            confirming.headline, confirming.countsLine, confirming.attentionLine,
            handedOff.headline, handedOff.countsLine, handedOff.attentionLine,
            attention.headline, attention.countsLine, attention.attentionLine,
            off.headline, off.countsLine, off.attentionLine,
        ].compactMap(\.self)
        for rendered in renderedStrings {
            XCTAssertFalse(rendered.contains("waiting"))
            XCTAssertFalse(rendered.contains("in your journal"))
        }
    }

    func testManifestAndLocationSchemas() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)

        harness.engine.start(); await harness.engine.settled()
        harness.locationProvider.emitFix(Self.fix(alt: nil, vAcc: nil, speed: nil, course: nil))
        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertNotNil(entry.manifest.segment.range(of: #"^\d{6}_\d+$"#, options: .regularExpression))
        let manifestString = String(decoding: try Data(contentsOf: entry.manifestURL), as: UTF8.self)
        XCTAssertTrue(manifestString.contains(#""started_at":"#))
        XCTAssertTrue(manifestString.contains(#""fix_count":"#))

        let lines = try self.jsonLines(at: harness.storage.locationURL(directory: entry.directoryURL))
        let header = try XCTUnwrap(lines.first)
        XCTAssertEqual(Set(header.keys), ["schema", "kind", "source", "platform", "tier", "accuracy", "fix_count", "gap"])
        let fix = try XCTUnwrap(lines.dropFirst().first)
        XCTAssertEqual(Set(fix.keys), ["schema", "t", "lat", "lon", "h_acc", "alt", "v_acc", "speed", "course", "stationary"])
        XCTAssertEqual(fix["schema"] as? String, "solstone.location.fix/1")
        XCTAssertTrue(fix["alt"] is NSNull)
        XCTAssertTrue(fix["v_acc"] is NSNull)
        XCTAssertTrue(fix["speed"] is NSNull)
        XCTAssertTrue(fix["course"] is NSNull)
    }

    func testConservativeDeclarationsPersistAtAudioAndLocationSeams() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let directory = self.initialDirectory(in: harness)
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)
        var audioStartManifest: WatchSegmentManifest?
        var locationCreateManifest: WatchSegmentManifest?
        harness.recorder.startObservation = { _, _ in
            audioStartManifest = self.readManifestSynchronously(
                at: harness.storage.manifestURL(directory: directory)
            )
        }
        writer.writeDataObservations[locationURL.path] = {
            locationCreateManifest = self.readManifestSynchronously(
                at: harness.storage.manifestURL(directory: directory)
            )
        }

        harness.engine.start(); await harness.engine.settled()

        let persistedValue = await self.catalogEntries(for: harness.storage).first?.manifest
        let persisted = try XCTUnwrap(persistedValue)
        for manifest in [try XCTUnwrap(audioStartManifest), try XCTUnwrap(locationCreateManifest)] {
            XCTAssertEqual(manifest.state, .captured)
            XCTAssertEqual(manifest.id, persisted.id)
            XCTAssertEqual(manifest.sensors, [.audio, .location])
            XCTAssertEqual(manifest.sensors.count, 2)
        }
        harness.engine.stop(); await harness.engine.settled()
    }

    func testSecondManifestFailureRetainsOneConservativeResidueAcrossRelaunch() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let directory = self.initialDirectory(in: harness)
        let manifestURL = harness.storage.manifestURL(directory: directory)
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)
        writer.failWriteData(at: manifestURL, ordinal: 2)
        var firstManifest: WatchSegmentManifest?
        harness.recorder.startObservation = { _, _ in
            firstManifest = self.readManifestSynchronously(
                at: harness.storage.manifestURL(directory: directory)
            )
        }

        harness.engine.start(); await harness.engine.settled()

        let originalID = try XCTUnwrap(firstManifest?.id)
        let originalAudio = try Data(contentsOf: audioURL)
        let originalLocation = try Data(contentsOf: locationURL)
        XCTAssertEqual(harness.recorder.stopCallCount, 1)
        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        let manifests = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(manifests.count, 1)

        let relaunch = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted),
            audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .authorized),
            paths: harness.storage.paths,
            storageActor: harness.storageActor,
            clock: harness.clock,
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider(),
            notificationCenter: NotificationCenter()
        )
        relaunch.reconcileOnLaunch(); await relaunch.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.manifest.id, originalID)
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertTrue(entry.manifest.partial)
        XCTAssertEqual(entry.manifest.sensors, [.audio, .location])
        XCTAssertEqual(entry.manifest.sensors.count, 2)
        XCTAssertEqual(entry.manifest.duration, 12.3, accuracy: 0.001)
        XCTAssertEqual(try Data(contentsOf: harness.storage.audioURL(directory: entry.directoryURL)), originalAudio)
        XCTAssertEqual(try Data(contentsOf: harness.storage.locationURL(directory: entry.directoryURL)), originalLocation)
        XCTAssertTrue(writer.atomicReplaceURLs.contains(locationURL))
    }

    func testConservativeDeclarationsPreserveOrdinarySuccess() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        let audioURL = harness.storage.audioURL(directory: self.initialDirectory(in: harness))
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)

        harness.engine.start(); await harness.engine.settled()
        let openedIDValue = await self.catalogEntries(for: harness.storage).first?.manifest.id
        let openedID = try XCTUnwrap(openedIDValue)
        harness.locationProvider.emitFix(Self.fix())
        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.manifest.id, openedID)
        XCTAssertEqual(Set(entry.manifest.sensors), [.audio, .location])
        XCTAssertEqual(entry.manifest.sensors.count, 2)
        XCTAssertNotNil(entry.manifest.segment.range(of: #"^\d{6}_\d+$"#, options: .regularExpression))
        XCTAssertEqual(try self.jsonLines(at: harness.storage.locationURL(directory: entry.directoryURL)).first?["schema"] as? String, "solstone.location.segment/1")
    }

    func testProvenAbsentLocationDropsOnlyLocationDeclaration() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let directory = self.initialDirectory(in: harness)
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)
        writer.failWriteData(at: locationURL, ordinal: 1)

        harness.engine.start(); await harness.engine.settled()
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        let originalAudio = try Data(contentsOf: audioURL)
        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertTrue(entry.manifest.partial)
        XCTAssertEqual(entry.manifest.sensors, [.audio])
        XCTAssertEqual(try Data(contentsOf: harness.storage.audioURL(directory: entry.directoryURL)), originalAudio)
        let locationExists = await harness.storage.fileWriter.fileExists(at: harness.storage.locationURL(directory: entry.directoryURL))
        XCTAssertFalse(locationExists)
    }

    func testProvisionalLocationHeaderSurvivesCarryForwardAppendFailure() async throws {
        let writer = FailingWatchFileWriter(failAppend: true)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let directory = self.initialDirectory(in: harness)
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)
        harness.recorder.startObservation = { _, _ in
            harness.locationProvider.emitFix(Self.fix())
        }

        harness.engine.start(); await harness.engine.settled()

        let openingIDValue = await self.catalogEntries(for: harness.storage).first?.manifest.id
        let openingID = try XCTUnwrap(openingIDValue)
        XCTAssertTrue(writer.appendLineURLs.contains(locationURL))
        let locationExists = await harness.storage.fileWriter.fileExists(at: locationURL)
        XCTAssertTrue(locationExists)
        let originalAudio = try Data(contentsOf: audioURL)

        harness.engine.stop(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        let retainedAudioURL = harness.storage.audioURL(directory: entry.directoryURL)
        let retainedLocationURL = harness.storage.locationURL(directory: entry.directoryURL)
        XCTAssertEqual(entry.manifest.id, openingID)
        XCTAssertTrue(entry.manifest.partial)
        XCTAssertEqual(Set(entry.manifest.sensors), [.audio, .location])
        XCTAssertEqual(entry.manifest.sensors.count, 2)
        XCTAssertEqual(entry.manifest.fixCount, 0)
        XCTAssertTrue(entry.manifest.gap)
        XCTAssertEqual(try Data(contentsOf: retainedAudioURL), originalAudio)
        let retainedLocationExists = await harness.storage.fileWriter.fileExists(at: retainedLocationURL)
        XCTAssertTrue(retainedLocationExists)
        let header = try XCTUnwrap(self.jsonLines(at: retainedLocationURL).first)
        XCTAssertEqual(header["fix_count"] as? Int, 0)
        XCTAssertEqual(header["gap"] as? Bool, true)
        XCTAssertTrue(writer.atomicReplaceURLs.contains(locationURL))
    }

    func testProvenAbsentAudioDropsWholeResidueWithoutLocationSideEffects() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let directory = self.initialDirectory(in: harness)
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        await harness.audioProbe.setDuration(nil, forPath: audioURL.path)
        harness.recorder.startError = NSError(domain: "WatchCaptureTests.recorder", code: 1)
        var startCalls = 0
        var originalID: UUID?
        harness.recorder.startObservation = { _, _ in
            startCalls += 1
            originalID = self.readManifestSynchronously(
                at: harness.storage.manifestURL(directory: directory)
            )?.id
        }

        harness.engine.start(); await harness.engine.settled()
        XCTAssertEqual(startCalls, 1)
        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        XCTAssertFalse(writer.writeDataURLs.contains(locationURL))
        XCTAssertFalse(writer.appendLineURLs.contains(locationURL))
        let audioExists = await harness.storage.fileWriter.fileExists(at: audioURL)
        XCTAssertFalse(audioExists)
        let locationExists = await harness.storage.fileWriter.fileExists(at: locationURL)
        XCTAssertFalse(locationExists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        let relaunch = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted), audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .authorized),
            paths: harness.storage.paths,
            storageActor: harness.storageActor,
            clock: harness.clock,
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider(), notificationCenter: NotificationCenter()
        )
        relaunch.reconcileOnLaunch(); await relaunch.settled()

        let manifests = await self.catalogEntries(for: harness.storage)
        XCTAssertTrue(manifests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertNotNil(originalID)
    }

    func testCrashAtDeclarationBoundaryRemovesFullyAbsentResidue() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let directory = self.initialDirectory(in: harness)
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        await harness.audioProbe.setDuration(nil, forPath: audioURL.path)
        let imageURL = self.tempDirectory.appendingPathComponent("declaration-boundary", isDirectory: true)
        var capturedID: UUID?
        harness.recorder.startObservation = { _, _ in
            capturedID = self.readManifestSynchronously(
                at: harness.storage.manifestURL(directory: directory)
            )?.id
            XCTAssertTrue(harness.recorder.startURLs.isEmpty)
            XCTAssertFalse(writer.writeDataURLs.contains(locationURL))
            XCTAssertFalse(writer.appendLineURLs.contains(locationURL))
            try? FileManager.default.copyItem(at: harness.storage.rootURL, to: imageURL)
        }

        harness.engine.start(); await harness.engine.settled()

        let imageStorage = try WatchCaptureTestStorage(rootURL: imageURL)
        let imageEntries = await self.catalogEntries(for: imageStorage)
        XCTAssertEqual(imageEntries.count, 1)
        let imageEntry = try XCTUnwrap(imageEntries.first)
        XCTAssertEqual(imageEntry.manifest.id, capturedID)
        XCTAssertEqual(imageEntry.manifest.state, .captured)
        XCTAssertEqual(imageEntry.manifest.sensors, [.audio, .location])
        XCTAssertEqual(imageEntry.manifest.sensors.count, 2)
        let imageAudioExists = await imageStorage.fileWriter.fileExists(at: imageStorage.audioURL(directory: imageEntry.directoryURL))
        XCTAssertFalse(imageAudioExists)
        let imageLocationExists = await imageStorage.fileWriter.fileExists(at: imageStorage.locationURL(directory: imageEntry.directoryURL))
        XCTAssertFalse(imageLocationExists)

        let imageProbe = MockWatchAudioProbe()
        await imageProbe.setDuration(nil, forPath: imageStorage.audioURL(directory: imageEntry.directoryURL).path)
        let imageStorageActor = WatchCaptureStorageActor(
            paths: imageStorage.paths,
            fileWriter: imageStorage.fileWriter,
            audioProbe: imageProbe
        )
        let relaunch = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted), audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .authorized),
            paths: imageStorage.paths,
            storageActor: imageStorageActor,
            clock: harness.clock,
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider(), notificationCenter: NotificationCenter()
        )
        relaunch.reconcileOnLaunch(); await relaunch.settled()

        let imageEntriesAfterRelaunch = await self.catalogEntries(for: imageStorage)
        XCTAssertTrue(imageEntriesAfterRelaunch.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageEntry.directoryURL.path))
        let imageLocationStillExists = await imageStorage.fileWriter.fileExists(at: imageStorage.locationURL(directory: imageEntry.directoryURL))
        XCTAssertFalse(imageLocationStillExists)
    }

    func testAudioWrittenBeforeStartFailureDropsAbsentLocationOnRelaunch() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        let directory = self.initialDirectory(in: harness)
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)
        harness.recorder.writesBeforeStartError = true
        harness.recorder.startError = NSError(domain: "WatchCaptureTests.recorder", code: 2)
        var originalID: UUID?
        harness.recorder.startObservation = { _, _ in
            originalID = self.readManifestSynchronously(
                at: harness.storage.manifestURL(directory: directory)
            )?.id
        }

        harness.engine.start(); await harness.engine.settled()

        let originalAudio = try Data(contentsOf: audioURL)
        let relaunch = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted), audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .authorized),
            paths: harness.storage.paths,
            storageActor: harness.storageActor,
            clock: harness.clock,
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider(), notificationCenter: NotificationCenter()
        )
        relaunch.reconcileOnLaunch(); await relaunch.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.manifest.id, originalID)
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertTrue(entry.manifest.partial)
        XCTAssertEqual(Set(entry.manifest.sensors), [.audio])
        XCTAssertEqual(entry.manifest.sensors.count, 1)
        XCTAssertEqual(try Data(contentsOf: harness.storage.audioURL(directory: entry.directoryURL)), originalAudio)
        let retainedLocationExists = await harness.storage.fileWriter.fileExists(at: harness.storage.locationURL(directory: entry.directoryURL))
        XCTAssertFalse(retainedLocationExists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: locationURL.path))
    }

    func testOpeningFailureRetainsAudioAcrossUnknownEvidenceThenQueuesAfterRecovery() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        let directory = self.initialDirectory(in: harness)
        let audioURL = harness.storage.audioURL(directory: directory)
        harness.recorder.writesBeforeStartError = true
        harness.recorder.startError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        writer.failFileSize(at: audioURL)
        await harness.audioProbe.markIOUnknown(at: audioURL.path)

        harness.engine.start(); await harness.engine.settled()

        let openingValue = await self.catalogEntries(for: harness.storage).first
        let opening = try XCTUnwrap(openingValue)
        let originalID = opening.manifest.id
        let originalAudio = try Data(contentsOf: audioURL)
        XCTAssertEqual(opening.manifest.state, .captured)
        XCTAssertFalse(opening.manifest.lost)

        let firstRelaunch = self.relaunchEngine(for: harness)
        firstRelaunch.reconcileOnLaunch(); await firstRelaunch.settled()

        let retainedValue = await self.catalogEntries(for: harness.storage).first
        let retained = try XCTUnwrap(retainedValue)
        XCTAssertEqual(retained.manifest.id, originalID)
        XCTAssertEqual(retained.manifest.state, .captured)
        XCTAssertFalse(retained.manifest.lost)
        XCTAssertEqual(retained.manifest.sensors, [.audio])
        XCTAssertEqual(try Data(contentsOf: audioURL), originalAudio)
        XCTAssertFalse(writer.removeItemURLs.contains(audioURL))
        XCTAssertFalse(writer.removeItemURLs.contains(directory))

        writer.clearFileSizeFailure(at: audioURL)
        await harness.audioProbe.clearIOUnknown(at: audioURL.path)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)
        let secondRelaunch = self.relaunchEngine(for: harness)
        secondRelaunch.reconcileOnLaunch(); await secondRelaunch.settled()

        let queuedValue = await self.catalogEntries(for: harness.storage).first
        let queued = try XCTUnwrap(queuedValue)
        XCTAssertEqual(queued.manifest.id, originalID)
        XCTAssertEqual(queued.manifest.state, .queued)
        XCTAssertTrue(queued.manifest.partial)
        XCTAssertFalse(queued.manifest.lost)
        XCTAssertEqual(queued.manifest.duration, 12.3, accuracy: 0.001)
        XCTAssertEqual(
            try Data(contentsOf: harness.storage.audioURL(directory: queued.directoryURL)),
            originalAudio
        )
    }

    func testUnreadableLocationRetainsAudioProgressUntilSiblingRecovers() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let startedAt = harness.clock.now()
        let directory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .captured,
            sensors: [.audio, .location]
        )
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        try Data("audio".utf8).write(to: audioURL)
        try await harness.storageActor.openLocationLogHeader(at: locationURL)
        try await harness.storageActor.appendLocationFix(Self.fix(time: startedAt.addingTimeInterval(1)), at: locationURL)
        let originalIDValue = await self.catalogEntries(for: harness.storage).first?.manifest.id
        let originalID = try XCTUnwrap(originalIDValue)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)
        writer.failRead(at: locationURL)

        let firstRelaunch = self.relaunchEngine(for: harness)
        firstRelaunch.reconcileOnLaunch(); await firstRelaunch.settled()

        let retainedValue = await self.catalogEntries(for: harness.storage).first
        let retained = try XCTUnwrap(retainedValue)
        XCTAssertEqual(retained.manifest.id, originalID)
        XCTAssertEqual(retained.manifest.state, .captured)
        XCTAssertEqual(retained.manifest.duration, 12.3, accuracy: 0.001)
        XCTAssertFalse(retained.manifest.lost)
        XCTAssertEqual(Set(retained.manifest.sensors), [.audio, .location])
        let locationExists = await writer.fileExists(at: locationURL)
        XCTAssertTrue(locationExists)

        writer.clearReadFailure(at: locationURL)
        let secondRelaunch = self.relaunchEngine(for: harness)
        secondRelaunch.reconcileOnLaunch(); await secondRelaunch.settled()

        let queuedValue = await self.catalogEntries(for: harness.storage).first
        let queued = try XCTUnwrap(queuedValue)
        XCTAssertEqual(queued.manifest.id, originalID)
        XCTAssertEqual(queued.manifest.state, .queued)
        XCTAssertEqual(queued.manifest.fixCount, 1)
        XCTAssertFalse(queued.manifest.gap)
        XCTAssertEqual(queued.manifest.duration, 12.3, accuracy: 0.001)
    }

    func testUnknownLocationPresenceDoesNotCreateMediaWhileAudioAdvances() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let startedAt = harness.clock.now()
        let directory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .captured,
            sensors: [.audio, .location]
        )
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        try Data("audio".utf8).write(to: audioURL)
        let originalIDValue = await self.catalogEntries(for: harness.storage).first?.manifest.id
        let originalID = try XCTUnwrap(originalIDValue)
        await harness.audioProbe.setDuration(12.3, forPath: audioURL.path)
        writer.failFileSize(at: locationURL)

        let firstRelaunch = self.relaunchEngine(for: harness)
        firstRelaunch.reconcileOnLaunch(); await firstRelaunch.settled()

        let retainedValue = await self.catalogEntries(for: harness.storage).first
        let retained = try XCTUnwrap(retainedValue)
        XCTAssertEqual(retained.manifest.id, originalID)
        XCTAssertEqual(retained.manifest.state, .captured)
        XCTAssertEqual(retained.manifest.duration, 12.3, accuracy: 0.001)
        let locationExists = await writer.fileExists(at: locationURL)
        XCTAssertFalse(locationExists)
        XCTAssertFalse(writer.writeDataURLs.contains(locationURL))
        XCTAssertFalse(writer.atomicReplaceURLs.contains(locationURL))

        writer.clearFileSizeFailure(at: locationURL)
        let secondRelaunch = self.relaunchEngine(for: harness)
        secondRelaunch.reconcileOnLaunch(); await secondRelaunch.settled()

        let queuedValue = await self.catalogEntries(for: harness.storage).first
        let queued = try XCTUnwrap(queuedValue)
        XCTAssertEqual(queued.manifest.id, originalID)
        XCTAssertEqual(queued.manifest.state, .queued)
        XCTAssertEqual(queued.manifest.sensors, [.audio])
        XCTAssertEqual(queued.manifest.duration, 12.3, accuracy: 0.001)
        let queuedLocationExists = await writer.fileExists(at: harness.storage.locationURL(directory: queued.directoryURL))
        XCTAssertFalse(queuedLocationExists)
    }

    func testUnknownAudioRetainsLocationProgressUntilSiblingRecovers() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let startedAt = harness.clock.now()
        let directory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: startedAt,
            state: .captured,
            sensors: [.audio, .location]
        )
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        try Data("audio".utf8).write(to: audioURL)
        let originalAudio = try Data(contentsOf: audioURL)
        try await harness.storageActor.openLocationLogHeader(at: locationURL)
        try await harness.storageActor.appendLocationFix(Self.fix(time: startedAt.addingTimeInterval(1)), at: locationURL)
        let originalIDValue = await self.catalogEntries(for: harness.storage).first?.manifest.id
        let originalID = try XCTUnwrap(originalIDValue)
        writer.failFileSize(at: audioURL)

        let firstRelaunch = self.relaunchEngine(for: harness)
        firstRelaunch.reconcileOnLaunch(); await firstRelaunch.settled()

        let retainedValue = await self.catalogEntries(for: harness.storage).first
        let retained = try XCTUnwrap(retainedValue)
        XCTAssertEqual(retained.manifest.id, originalID)
        XCTAssertEqual(retained.manifest.state, .captured)
        XCTAssertEqual(retained.manifest.fixCount, 1)
        XCTAssertFalse(retained.manifest.gap)
        XCTAssertFalse(retained.manifest.lost)
        XCTAssertEqual(try Data(contentsOf: audioURL), originalAudio)
        XCTAssertTrue(writer.atomicReplaceURLs.contains(locationURL))

        writer.clearFileSizeFailure(at: audioURL)
        await harness.audioProbe.markIOUnknown(at: audioURL.path)
        let probeUnknownRelaunch = self.relaunchEngine(for: harness)
        probeUnknownRelaunch.reconcileOnLaunch(); await probeUnknownRelaunch.settled()

        let probeUnknownValue = await self.catalogEntries(for: harness.storage).first
        let probeUnknown = try XCTUnwrap(probeUnknownValue)
        XCTAssertEqual(probeUnknown.manifest.id, originalID)
        XCTAssertEqual(probeUnknown.manifest.state, .captured)
        XCTAssertEqual(probeUnknown.manifest.fixCount, 1)
        XCTAssertFalse(probeUnknown.manifest.lost)
        XCTAssertEqual(try Data(contentsOf: audioURL), originalAudio)

        await harness.audioProbe.clearIOUnknown(at: audioURL.path)
        await harness.audioProbe.setDuration(23.4, forPath: audioURL.path)
        let secondRelaunch = self.relaunchEngine(for: harness)
        secondRelaunch.reconcileOnLaunch(); await secondRelaunch.settled()

        let queuedValue = await self.catalogEntries(for: harness.storage).first
        let queued = try XCTUnwrap(queuedValue)
        XCTAssertEqual(queued.manifest.id, originalID)
        XCTAssertEqual(queued.manifest.state, .queued)
        XCTAssertEqual(queued.manifest.duration, 23.4, accuracy: 0.001)
        XCTAssertFalse(queued.manifest.lost)
        XCTAssertEqual(
            try Data(contentsOf: harness.storage.audioURL(directory: queued.directoryURL)),
            originalAudio
        )
    }

    func testRolloverOpeningFailureDiscardsConfirmedUndecodableAudio() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        let successorDirectory = self.successorDirectory(in: harness)
        let successorAudioURL = harness.storage.audioURL(directory: successorDirectory)
        await harness.audioProbe.setDuration(nil, forPath: successorAudioURL.path)
        harness.recorder.writesBeforeStartError = true
        harness.recorder.startError = NSError(domain: "WatchCaptureTests.recorder", code: 4)

        harness.clock.advance(by: WatchCaptureTiming.segmentDurationSeconds)
        await self.drain(until: { !harness.engine.ownerPresentation.isSessionRunning })
        await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: successorDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: successorAudioURL.path))
    }

    func testOpeningFailureConfirmedUndecodableAudioWithLocationQueuesLocationOnly() async throws {
        let harness = try self.makeHarness(locationAuthorization: .authorized)
        let startedAt = harness.clock.now()
        let directory = self.initialDirectory(in: harness)
        let audioURL = harness.storage.audioURL(directory: directory)
        let locationURL = harness.storage.locationURL(directory: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Exact 28-byte M4A ftyp header stub alongside a valid location fix.
        let headerStub = Data([
            0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70,
            0x4D, 0x34, 0x41, 0x20, 0x00, 0x00, 0x00, 0x00,
            0x4D, 0x34, 0x41, 0x20, 0x6D, 0x70, 0x34, 0x32,
            0x69, 0x73, 0x6F, 0x6D,
        ])
        try headerStub.write(to: audioURL)
        try Data("{\"ts\":\"2026-11-22T18:03:02Z\",\"lat\":40.0,\"lon\":-105.0}\n".utf8).write(to: locationURL)
        let manifest = WatchSegmentManifest(
            id: UUID(),
            day: harness.storage.dayString(for: startedAt),
            segment: harness.storage.provisionalSegmentString(for: startedAt),
            startedAt: startedAt,
            duration: 0,
            sensors: [.audio, .location],
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .captured,
            failureReason: nil
        )
        try await harness.storageActor.writeManifest(
            manifest,
            ensuringDirectory: false,
            transactionClass: .captureSafety
        )
        await harness.audioProbe.setDuration(nil, forPath: audioURL.path)

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 1)
        let queued = try XCTUnwrap(entries.first)
        XCTAssertEqual(queued.manifest.state, .queued)
        XCTAssertFalse(queued.manifest.lost)
        XCTAssertEqual(queued.manifest.sensors, [.location])
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.storage.audioURL(directory: queued.directoryURL).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.storage.locationURL(directory: queued.directoryURL).path))
    }

    func testLiveAudioProbeClassifiesHeaderOnlyAndZeroByteStubsAsConfirmedUndecodable() async throws {
        let probe = LiveWatchAudioProbe()

        let stubURL = self.tempDirectory.appendingPathComponent("header-stub.m4a")
        let headerStub = Data([
            0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70,
            0x4D, 0x34, 0x41, 0x20, 0x00, 0x00, 0x00, 0x00,
            0x4D, 0x34, 0x41, 0x20, 0x6D, 0x70, 0x34, 0x32,
            0x69, 0x73, 0x6F, 0x6D,
        ])
        try headerStub.write(to: stubURL)
        let stubResult = await probe.probe(at: stubURL)
        XCTAssertEqual(stubResult, .confirmedUndecodable)

        let zeroByteURL = self.tempDirectory.appendingPathComponent("zero-byte.m4a")
        try Data().write(to: zeroByteURL)
        let zeroResult = await probe.probe(at: zeroByteURL)
        XCTAssertEqual(zeroResult, .confirmedUndecodable)
    }

    func testLiveWatchAudioRecorderDeletesHeaderStubWhenRecordReturnsFalse() throws {
        final class FailingRecordAudioRecorder: AVAudioRecorder {
            let stubBytes: Data
            var deleteRecordingCalled = false

            init(url: URL, settings: [String: Any], stubBytes: Data) throws {
                self.stubBytes = stubBytes
                try super.init(url: url, settings: settings)
            }

            override func record() -> Bool {
                try? self.stubBytes.write(to: self.url)
                return false
            }

            override func deleteRecording() -> Bool {
                self.deleteRecordingCalled = true
                try? FileManager.default.removeItem(at: self.url)
                return true
            }
        }

        let stubBytes = Data([
            0x00, 0x00, 0x00, 0x1C, 0x66, 0x74, 0x79, 0x70,
            0x4D, 0x34, 0x41, 0x20, 0x00, 0x00, 0x00, 0x00,
            0x4D, 0x34, 0x41, 0x20, 0x6D, 0x70, 0x34, 0x32,
            0x69, 0x73, 0x6F, 0x6D,
        ])
        let audioURL = self.tempDirectory.appendingPathComponent("failed-start.m4a")
        var createdRecorder: FailingRecordAudioRecorder?
        let recorder = LiveWatchAudioRecorder(
            recorderFactory: { url, settings in
                let fake = try FailingRecordAudioRecorder(url: url, settings: settings, stubBytes: stubBytes)
                createdRecorder = fake
                return fake
            },
            microphonePermissionProvider: { .granted }
        )

        XCTAssertThrowsError(try recorder.start(url: audioURL, source: WatchCaptureSourceToken(sessionID: "test")))
        XCTAssertEqual(createdRecorder?.deleteRecordingCalled, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: WatchAudioPackaging.recordingURL(for: audioURL).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testLiveAudioProbeSeparatesReadableCorruptionFromMissingMedia() async throws {
        let probe = LiveWatchAudioProbe()
        let corruptURL = self.tempDirectory.appendingPathComponent("readable-corrupt.m4a")
        let missingURL = self.tempDirectory.appendingPathComponent("missing.m4a")
        try Data("not an audio file".utf8).write(to: corruptURL)

        let corruptResult = await probe.probe(at: corruptURL)
        let missingResult = await probe.probe(at: missingURL)
        XCTAssertEqual(corruptResult, .confirmedUndecodable)
        XCTAssertEqual(missingResult, .ioUnknown)

        let validURL = self.tempDirectory.appendingPathComponent("valid.caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let validFile = try AVAudioFile(forWriting: validURL, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
        buffer.frameLength = 44100
        try validFile.write(from: buffer)
        let validResult = await probe.probe(at: validURL)
        if case .decodable(let duration) = validResult {
            XCTAssertEqual(duration, 1.0, accuracy: 0.05)
        } else {
            XCTFail("Expected .decodable result for valid audio file, got \(validResult)")
        }

        XCTAssertEqual(
            LiveWatchAudioProbe.classification(
                for: NSError(domain: NSOSStatusErrorDomain, code: 0x6474_613F)
            ),
            .confirmedUndecodable
        )
        XCTAssertEqual(
            LiveWatchAudioProbe.classification(
                for: NSError(domain: NSOSStatusErrorDomain, code: 0x1234_5678)
            ),
            .ioUnknown
        )
        XCTAssertEqual(
            LiveWatchAudioProbe.classification(
                for: NSError(domain: NSOSStatusErrorDomain, code: 0x7768_743F)
            ),
            .ioUnknown
        )
    }

    func testProbePathsDoNotLoadWholeFileData() throws {
        let storageSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/WatchCapture/WatchCaptureStorageActor.swift"),
            encoding: .utf8
        )
        let recorderSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/WatchCapture/LiveWatchAudioRecorder.swift"),
            encoding: .utf8
        )
        let probeSection = try XCTUnwrap(storageSource.components(separatedBy: "func probeAudio(at url: URL)").last?.components(separatedBy: "func scanCatalog").first)
        XCTAssertFalse(probeSection.contains("readData("))
        XCTAssertFalse(probeSection.contains("Data(contentsOf:"))
        XCTAssertFalse(recorderSource.contains("readData("))
        XCTAssertFalse(recorderSource.contains("Data(contentsOf:"))
    }

    func testSegmentDirectoryCollisionsDoNotOverwriteExistingData() async throws {
        let storage = try WatchCaptureTestStorage(
            rootURL: self.tempDirectory.appendingPathComponent("Collision-\(UUID().uuidString)", isDirectory: true)
        )
        let storageActor = WatchCaptureStorageActor(
            paths: storage.paths,
            fileWriter: storage.fileWriter
        )
        let startedAt = Date(timeIntervalSince1970: 1_713_624_000)
        let day = storage.dayString(for: startedAt)
        let provisional = storage.provisionalSegmentString(for: startedAt)
        let existing = try await storageActor.prepareSegmentDirectory(day: day, segment: provisional)
        let marker = existing.appendingPathComponent("marker.txt", isDirectory: false)
        try Data("original".utf8).write(to: marker)

        do {
            _ = try await storageActor.prepareSegmentDirectory(day: day, segment: provisional)
            XCTFail("expected segment-directory collision")
        } catch {
        }
        XCTAssertEqual(String(decoding: try Data(contentsOf: marker), as: UTF8.self), "original")

        let source = try await storageActor.prepareSegmentDirectory(day: day, segment: "120000_1")
        let destination = try await storageActor.prepareSegmentDirectory(day: day, segment: "120000_300")
        let destinationMarker = destination.appendingPathComponent("marker.txt", isDirectory: false)
        try Data("destination".utf8).write(to: destinationMarker)

        do {
            _ = try await storageActor.moveSegmentDirectoryIfNeeded(
                currentURL: source,
                day: day,
                currentSegment: "120000_1",
                finalSegment: "120000_300"
            )
            XCTFail("expected segment-directory move collision")
        } catch {
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(String(decoding: try Data(contentsOf: destinationMarker), as: UTF8.self), "destination")
    }

    func testSessionStartInitialHistoryEntryStampsLastObservedAtAndEnvironment() async throws {
        let env = MockWatchRelayDiagnosticsEnvironmentProvider()
        let harness = try self.makeHarness(locationAuthorization: .denied, environmentProvider: env)
        let startTime = harness.clock.now()
        harness.engine.start(); await harness.engine.settled()
        let record = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(record).sessionID
        let entry = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let entryValue = try XCTUnwrap(entry)
        XCTAssertEqual(entryValue.lastObservedAt, startTime)
        XCTAssertEqual(entryValue.batteryLevelAtEnd, env.value.watchBatteryLevel.value)
        XCTAssertEqual(entryValue.batteryStateAtEnd, env.value.watchBatteryState.value)
        XCTAssertEqual(entryValue.lowPowerModeEnabledAtEnd, env.value.watchLowPowerModeEnabled.value)
        XCTAssertEqual(entryValue.thermalStateAtEnd, env.value.watchThermalState.value)
        XCTAssertEqual(entryValue.segmentsProduced, 0)
        harness.engine.stop(); await harness.engine.settled()
    }

    func testReconcileOnFreshEngineDoesNotRestampKilledSessionHistoryObservation() async throws {
        let rootURL = self.tempDirectory.appendingPathComponent("c5-reconcile-fresh-\(UUID().uuidString)", isDirectory: true)
        let storage = try WatchCaptureTestStorage(rootURL: rootURL, fileWriter: FoundationWatchFileWriter())
        let clock = MockObserverClock(now: Date(timeIntervalSince1970: 1_713_624_000))
        let audioProbe = MockWatchAudioProbe()
        let storageActor = WatchCaptureStorageActor(paths: storage.paths, fileWriter: storage.fileWriter, audioProbe: audioProbe)
        let deadSessionID = "dead-session-c5"
        let startedAt = clock.now().addingTimeInterval(-600)
        let lastObserved = clock.now().addingTimeInterval(-300)

        // Plant unclean .persisted segment on disk
        let day = storage.dayString(for: startedAt)
        let segment = storage.provisionalSegmentString(for: startedAt)
        let directory = try await storageActor.prepareSegmentDirectory(day: day, segment: segment)
        let manifest = WatchSegmentManifest(
            id: UUID(),
            day: day,
            segment: segment,
            startedAt: startedAt,
            duration: 0,
            sensors: [.audio],
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .persisted,
            failureReason: nil,
            deliveredAt: nil,
            batteryLevel: 0.88,
            batteryState: "unplugged",
            lowPowerMode: true,
            powerSampledAt: startedAt
        )
        try await storageActor.writeManifest(manifest, ensuringDirectory: false, transactionClass: .captureSafety)
        let audioURL = storage.audioURL(directory: directory)
        try Data("audio".utf8).write(to: audioURL)
        await audioProbe.setDuration(30, forPath: audioURL.path)

        // Dead-session active record
        let record = WatchCaptureSessionRecord(
            sessionID: deadSessionID,
            startedAt: startedAt,
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil,
            segmentsProduced: 0
        )
        try await storageActor.writeSessionRecord(record, transactionClass: .captureSafety)

        // Dead-session history row with known values
        let deadEntry = WatchCaptureSessionHistoryEntry(
            sessionID: deadSessionID,
            startedAt: startedAt,
            terminalAt: nil,
            terminalReason: nil,
            terminalDisposition: nil,
            startRefusalReason: nil,
            settingsRoute: nil,
            audioArmed: true,
            audioSessionIsActive: true,
            locationArmed: false,
            segmentsProduced: 0,
            batteryLevelAtEnd: 0.77,
            batteryStateAtEnd: "unplugged",
            lowPowerModeEnabledAtEnd: false,
            thermalStateAtEnd: "nominal",
            lastVerifiedAudioAt: lastObserved,
            lastAudioCurrentTime: 299.5,
            zeroAudioCurrentTimeObservationCount: 0,
            lastObservedAt: lastObserved,
            locationAdvisory: nil,
            persistenceAdvisory: nil
        )
        try await storageActor.upsertSessionHistory(deadEntry, asOf: lastObserved, transactionClass: .captureSafety)

        // Advance clock to recovery time
        clock.advance(by: 60)

        // Fresh Engine B with DIFFERENT environment
        let envB = MockWatchRelayDiagnosticsEnvironmentProvider()
        envB.value = WatchRelayDiagnosticsEnvironmentSnapshot(
            watchAppMarketingVersion: .available("0.2.0"),
            watchAppBuild: .available("99"),
            watchOSVersion: .available("27.0"),
            watchBatteryLevel: .available(0.12),
            watchBatteryState: .available("charging"),
            watchLowPowerModeEnabled: .available(true),
            watchThermalState: .available("serious")
        )
        let engineB = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted),
            audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .denied),
            paths: storage.paths,
            storageActor: storageActor,
            clock: clock,
            environmentProvider: envB,
            notificationCenter: NotificationCenter()
        )
        engineB.reconcileOnLaunch(); await engineB.settled()

        let history = await storageActor.sessionHistoryEntry(
            sessionID: deadSessionID,
            asOf: clock.now(),
            transactionClass: .captureSafety
        )
        let historyValue = try XCTUnwrap(history)
        XCTAssertEqual(historyValue.lastObservedAt, lastObserved)
        XCTAssertEqual(historyValue.batteryLevelAtEnd, 0.77)
        XCTAssertEqual(historyValue.batteryStateAtEnd, "unplugged")
        XCTAssertEqual(historyValue.lowPowerModeEnabledAtEnd, false)
        XCTAssertEqual(historyValue.thermalStateAtEnd, "nominal")
        XCTAssertEqual(historyValue.lastAudioCurrentTime, 299.5)
        XCTAssertEqual(historyValue.zeroAudioCurrentTimeObservationCount, 0)
        XCTAssertEqual(historyValue.lastVerifiedAudioAt, lastObserved)
        XCTAssertEqual(historyValue.segmentsProduced, 1)
        XCTAssertEqual(historyValue.terminalReason, .processExitedWhileActive)
        XCTAssertEqual(historyValue.terminalDisposition, .inferredStoppedItself)
    }

    func testReconcileWithLeftoverMatchingTokenDoesNotRestampSessionHistory() async throws {
        let env = MockWatchRelayDiagnosticsEnvironmentProvider()
        let harness = try self.makeHarness(locationAuthorization: .denied, environmentProvider: env)
        harness.engine.start(); await harness.engine.settled()
        let record = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(record).sessionID

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()

        harness.engine.stop(); await harness.engine.settled()

        let postTerminalRead = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let postTerminalEntry = try XCTUnwrap(postTerminalRead)

        // Re-assign leftover token
        harness.engine.ownerSourceToken = WatchCaptureSourceToken(sessionID: sessionID)

        // Mutate environmentProvider.value so a bug would restamp
        env.value = WatchRelayDiagnosticsEnvironmentSnapshot(
            watchAppMarketingVersion: .available("0.9.0"),
            watchAppBuild: .available("999"),
            watchOSVersion: .available("29.0"),
            watchBatteryLevel: .available(0.05),
            watchBatteryState: .available("charging"),
            watchLowPowerModeEnabled: .available(true),
            watchThermalState: .available("critical")
        )

        // Plant unclean .persisted segment for that session id
        let captureDate = harness.clock.now().addingTimeInterval(-100)
        let day = harness.storage.dayString(for: captureDate)
        let segment = harness.storage.provisionalSegmentString(for: captureDate)
        let directory = try await harness.storageActor.prepareSegmentDirectory(day: day, segment: segment)
        let manifest = WatchSegmentManifest(
            id: UUID(),
            day: day,
            segment: segment,
            startedAt: captureDate,
            duration: 0,
            sensors: [.audio],
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .persisted,
            failureReason: nil,
            deliveredAt: nil,
            batteryLevel: 0.88,
            batteryState: "unplugged",
            lowPowerMode: true,
            powerSampledAt: captureDate
        )
        try await harness.storageActor.writeManifest(manifest, ensuringDirectory: false, transactionClass: .captureSafety)
        let audioURL = harness.storage.audioURL(directory: directory)
        try Data("audio".utf8).write(to: audioURL)
        await harness.audioProbe.setDuration(30, forPath: audioURL.path)

        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let historyAfterReconcileRead = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let historyAfterReconcile = try XCTUnwrap(historyAfterReconcileRead)

        XCTAssertEqual(historyAfterReconcile.lastObservedAt, postTerminalEntry.lastObservedAt)
        XCTAssertEqual(historyAfterReconcile.batteryLevelAtEnd, postTerminalEntry.batteryLevelAtEnd)
        XCTAssertEqual(historyAfterReconcile.batteryStateAtEnd, postTerminalEntry.batteryStateAtEnd)
        XCTAssertEqual(historyAfterReconcile.lowPowerModeEnabledAtEnd, postTerminalEntry.lowPowerModeEnabledAtEnd)
        XCTAssertEqual(historyAfterReconcile.thermalStateAtEnd, postTerminalEntry.thermalStateAtEnd)
    }

    func testLiveRolloverAdvancesLastObservedAtAndRefreshesEnvironment() async throws {
        let env = MockWatchRelayDiagnosticsEnvironmentProvider()
        let harness = try self.makeHarness(locationAuthorization: .denied, environmentProvider: env)
        harness.engine.start(); await harness.engine.settled()
        let record = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(record).sessionID

        let startEntryRead = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let startEntry = try XCTUnwrap(startEntryRead)
        let startStamp = try XCTUnwrap(startEntry.lastObservedAt)

        // Mutate env.value so fields differ from start
        env.value = WatchRelayDiagnosticsEnvironmentSnapshot(
            watchAppMarketingVersion: .available("0.1.0"),
            watchAppBuild: .available("55"),
            watchOSVersion: .available("26.0"),
            watchBatteryLevel: .available(0.62),
            watchBatteryState: .available("charging"),
            watchLowPowerModeEnabled: .available(true),
            watchThermalState: .available("fair")
        )

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.clock.advance(by: 300)
        await self.drain(until: {
            let manifests = await self.catalogEntries(for: harness.storage).map(\.manifest)
            return harness.recorder.startURLs.count == 2
                && manifests.contains { $0.state == .queued }
        })
        await harness.engine.settled()

        let rolloverEntryRead = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let rolloverEntry = try XCTUnwrap(rolloverEntryRead)
        let rolloverStamp = try XCTUnwrap(rolloverEntry.lastObservedAt)
        XCTAssertGreaterThan(rolloverStamp, startStamp)
        XCTAssertEqual(rolloverEntry.batteryLevelAtEnd, env.value.watchBatteryLevel.value)
        XCTAssertEqual(rolloverEntry.batteryStateAtEnd, env.value.watchBatteryState.value)
        XCTAssertEqual(rolloverEntry.lowPowerModeEnabledAtEnd, env.value.watchLowPowerModeEnabled.value)
        XCTAssertEqual(rolloverEntry.thermalStateAtEnd, env.value.watchThermalState.value)
        XCTAssertEqual(rolloverEntry.segmentsProduced, 1)

        harness.engine.stop(); await harness.engine.settled()
    }

    func testCleanStopDoesNotObserveAfterTerminal() async throws {
        let env = MockWatchRelayDiagnosticsEnvironmentProvider()
        let harness = try self.makeHarness(locationAuthorization: .denied, environmentProvider: env)
        harness.engine.start(); await harness.engine.settled()
        let record = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(record).sessionID

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()

        // Stop the session
        harness.engine.stop(); await harness.engine.settled()

        let terminalEntryRead = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let terminalEntry = try XCTUnwrap(terminalEntryRead)
        let terminalAt = try XCTUnwrap(terminalEntry.terminalAt)
        if let lastObservedAt = terminalEntry.lastObservedAt {
            XCTAssertLessThanOrEqual(lastObservedAt, terminalAt)
        }
        XCTAssertFalse(terminalEntry.audioArmed)
        XCTAssertFalse(terminalEntry.audioSessionIsActive)
        XCTAssertFalse(terminalEntry.locationArmed)
        XCTAssertEqual(terminalEntry.terminalReason, .ownerStopped)
        XCTAssertEqual(terminalEntry.terminalDisposition, .ownerStopped)
    }

    func testLastObservedAtIsNeverLoweredOnceSet() async throws {
        // Path 1: start -> rollover -> clean stop
        do {
            let harness = try self.makeHarness(locationAuthorization: .denied)
            let startTime = harness.clock.now()
            harness.engine.start(); await harness.engine.settled()
            let record = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
            let sessionID = try XCTUnwrap(record).sessionID

            let startEntryRead = await harness.storageActor.sessionHistoryEntry(
                sessionID: sessionID, asOf: harness.clock.now(), transactionClass: .captureSafety
            )
            let startEntry = try XCTUnwrap(startEntryRead)
            let startObserved = try XCTUnwrap(startEntry.lastObservedAt)
            XCTAssertEqual(startObserved, startTime)

            await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
            harness.clock.advance(by: 300)
            await self.drain(until: { harness.recorder.startURLs.count == 2 })
            await harness.engine.settled()

            let rolloverEntryRead = await harness.storageActor.sessionHistoryEntry(
                sessionID: sessionID, asOf: harness.clock.now(), transactionClass: .captureSafety
            )
            let rolloverEntry = try XCTUnwrap(rolloverEntryRead)
            let rolloverObserved = try XCTUnwrap(rolloverEntry.lastObservedAt)
            XCTAssertGreaterThanOrEqual(rolloverObserved, startObserved)

            harness.engine.stop(); await harness.engine.settled()

            let stopEntryRead = await harness.storageActor.sessionHistoryEntry(
                sessionID: sessionID, asOf: harness.clock.now(), transactionClass: .captureSafety
            )
            let stopEntry = try XCTUnwrap(stopEntryRead)
            let stopObserved = try XCTUnwrap(stopEntry.lastObservedAt)
            XCTAssertGreaterThanOrEqual(stopObserved, rolloverObserved)
        }

        // Path 2: start -> rollover -> kill (engine = nil) -> fresh reconcileOnLaunch()
        do {
            let rootURL = self.tempDirectory.appendingPathComponent("c9-path2-\(UUID().uuidString)", isDirectory: true)
            let storage = try WatchCaptureTestStorage(rootURL: rootURL, fileWriter: FoundationWatchFileWriter())
            let clock = MockObserverClock(now: Date(timeIntervalSince1970: 1_713_624_000))
            let storageActor = WatchCaptureStorageActor(paths: storage.paths, fileWriter: storage.fileWriter)
            let recorder = MockWatchAudioRecorder(microphonePermission: .granted)
            let audioSession = MockWatchAudioSession()
            let locationProvider = MockWatchLocationProvider(authorizationStatus: .denied)
            let notificationCenter = NotificationCenter()

            var engine: WatchCaptureEngine? = WatchCaptureEngine(
                audioRecorder: recorder,
                audioSession: audioSession,
                locationProvider: locationProvider,
                paths: storage.paths,
                storageActor: storageActor,
                clock: clock,
                notificationCenter: notificationCenter
            )
            engine?.start(); await engine?.settled()
            let record = try await storageActor.readSessionRecord(transactionClass: .captureSafety)
            let sessionID = try XCTUnwrap(record).sessionID

            await self.drain(until: { self.pendingSleeperCount(in: clock) >= 2 })
            clock.advance(by: 300)
            await self.drain(until: { recorder.startURLs.count == 2 })
            await engine?.settled()

            let preKillRead = await storageActor.sessionHistoryEntry(
                sessionID: sessionID, asOf: clock.now(), transactionClass: .captureSafety
            )
            let preKillEntry = try XCTUnwrap(preKillRead)
            let preKillObserved = try XCTUnwrap(preKillEntry.lastObservedAt)

            engine = nil
            clock.advance(by: 60)

            let freshEngine = WatchCaptureEngine(
                audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted),
                audioSession: MockWatchAudioSession(),
                locationProvider: MockWatchLocationProvider(authorizationStatus: .denied),
                paths: storage.paths,
                storageActor: storageActor,
                clock: clock,
                notificationCenter: NotificationCenter()
            )
            freshEngine.reconcileOnLaunch(); await freshEngine.settled()

            let postReconcileRead = await storageActor.sessionHistoryEntry(
                sessionID: sessionID, asOf: clock.now(), transactionClass: .captureSafety
            )
            let postReconcileEntry = try XCTUnwrap(postReconcileRead)
            let postReconcileObserved = try XCTUnwrap(postReconcileEntry.lastObservedAt)
            XCTAssertGreaterThanOrEqual(postReconcileObserved, preKillObserved)
        }

        // Path 3: start -> rollover, then call refuseStart directly on that engine
        do {
            let harness = try self.makeHarness(locationAuthorization: .denied)
            harness.engine.start(); await harness.engine.settled()
            let record = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
            let sessionID = try XCTUnwrap(record).sessionID

            await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
            harness.clock.advance(by: 300)
            await self.drain(until: { harness.recorder.startURLs.count == 2 })
            await harness.engine.settled()

            let preRefusalRead = await harness.storageActor.sessionHistoryEntry(
                sessionID: sessionID, asOf: harness.clock.now(), transactionClass: .captureSafety
            )
            let preRefusalEntry = try XCTUnwrap(preRefusalRead)
            let preRefusalObserved = try XCTUnwrap(preRefusalEntry.lastObservedAt)

            // Direct refusal call
            await harness.engine.refuseStart(.audioArmFailed, error: .permissionDenied)

            let postRefusalRead = await harness.storageActor.sessionHistoryEntry(
                sessionID: sessionID, asOf: harness.clock.now(), transactionClass: .captureSafety
            )
            let postRefusalEntry = try XCTUnwrap(postRefusalRead)
            let postRefusalObserved = try XCTUnwrap(postRefusalEntry.lastObservedAt)
            XCTAssertEqual(postRefusalObserved, preRefusalObserved)
        }
    }

    func testLiveSegmentRolloverStampsInRunObservation() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        let record = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(record).sessionID
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        let rolloverTime = harness.clock.now().addingTimeInterval(300)
        harness.clock.advance(by: 300)
        await self.drain(until: {
            let manifests = await self.catalogEntries(for: harness.storage).map(\.manifest)
            return harness.recorder.startURLs.count == 2
                && manifests.contains { $0.state == .queued }
        })
        await harness.engine.settled()

        let entry = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let entryValue = try XCTUnwrap(entry)
        XCTAssertEqual(entryValue.lastObservedAt, rolloverTime)
        XCTAssertEqual(entryValue.segmentsProduced, 1)
        XCTAssertTrue(entryValue.audioArmed)
        XCTAssertTrue(entryValue.audioSessionIsActive)
        XCTAssertNotNil(entryValue.batteryLevelAtEnd)
        XCTAssertNotNil(entryValue.batteryStateAtEnd)
        XCTAssertNotNil(entryValue.lowPowerModeEnabledAtEnd)
        XCTAssertNotNil(entryValue.thermalStateAtEnd)
        harness.engine.stop(); await harness.engine.settled()
    }

    func testReconciliationUncleanRecoveryDoesNotStampInRunObservation() async throws {
        let storage = try WatchCaptureTestStorage(
            rootURL: self.tempDirectory.appendingPathComponent("reconcile-unclean-\(UUID().uuidString)", isDirectory: true),
            fileWriter: FoundationWatchFileWriter()
        )
        let clock = MockObserverClock(now: Date(timeIntervalSince1970: 1_713_624_000))
        let storageActor = WatchCaptureStorageActor(paths: storage.paths, fileWriter: storage.fileWriter)
        let uncleanSessionID = "unclean-session-1"
        let startedAt = clock.now().addingTimeInterval(-600)
        _ = try await self.writeManifest(
            storage: storage,
            startedAt: startedAt,
            state: .persisted,
            sensors: [.audio]
        )

        let initialRecord = WatchCaptureSessionRecord(
            sessionID: uncleanSessionID,
            startedAt: startedAt,
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil,
            segmentsProduced: 0
        )
        try await storageActor.writeSessionRecord(initialRecord, transactionClass: .captureSafety)

        let engine = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted),
            audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .denied),
            paths: storage.paths,
            storageActor: storageActor,
            clock: clock,
            notificationCenter: NotificationCenter()
        )
        engine.reconcileOnLaunch(); await engine.settled()

        let history = await storageActor.sessionHistoryEntry(
            sessionID: uncleanSessionID,
            asOf: clock.now(),
            transactionClass: .captureSafety
        )
        let historyValue = try XCTUnwrap(history)
        XCTAssertNil(historyValue.lastObservedAt)
        XCTAssertEqual(historyValue.terminalReason, .processExitedWhileActive)
        XCTAssertEqual(historyValue.terminalDisposition, .inferredStoppedItself)
        XCTAssertEqual(historyValue.segmentsProduced, 1)
    }

    func testLiveSessionKilledAfterRolloverPreservesLastObservedAtOnRestart() async throws {
        let rootURL = self.tempDirectory.appendingPathComponent("killed-session-\(UUID().uuidString)", isDirectory: true)
        let storage = try WatchCaptureTestStorage(rootURL: rootURL, fileWriter: FoundationWatchFileWriter())
        let clock = MockObserverClock(now: Date(timeIntervalSince1970: 1_713_624_000))
        let storageActor = WatchCaptureStorageActor(paths: storage.paths, fileWriter: storage.fileWriter)
        let recorder = MockWatchAudioRecorder(microphonePermission: .granted)
        let audioSession = MockWatchAudioSession()
        let locationProvider = MockWatchLocationProvider(authorizationStatus: .denied)
        let notificationCenter = NotificationCenter()

        var engine: WatchCaptureEngine? = WatchCaptureEngine(
            audioRecorder: recorder,
            audioSession: audioSession,
            locationProvider: locationProvider,
            paths: storage.paths,
            storageActor: storageActor,
            clock: clock,
            notificationCenter: notificationCenter
        )
        engine?.start(); await engine?.settled()
        let record = try await storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(record).sessionID
        await self.drain(until: { self.pendingSleeperCount(in: clock) >= 2 })
        let rolloverTime = clock.now().addingTimeInterval(300)
        clock.advance(by: 300)
        await self.drain(until: { recorder.startURLs.count == 2 })
        await engine?.settled()

        let preKillHistory = await storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: clock.now(),
            transactionClass: .captureSafety
        )
        XCTAssertEqual(preKillHistory?.lastObservedAt, rolloverTime)

        // Drop process / engine without calling stop()
        engine = nil
        clock.advance(by: 60)
        let restartTime = clock.now()

        let restartEngine = WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted),
            audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .denied),
            paths: storage.paths,
            storageActor: storageActor,
            clock: clock,
            notificationCenter: NotificationCenter()
        )
        restartEngine.reconcileOnLaunch(); await restartEngine.settled()

        let postRecoveryHistory = await storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: clock.now(),
            transactionClass: .captureSafety
        )
        let recovered = try XCTUnwrap(postRecoveryHistory)
        XCTAssertEqual(recovered.lastObservedAt, rolloverTime)
        XCTAssertEqual(recovered.terminalReason, .processExitedWhileActive)
        XCTAssertEqual(recovered.terminalDisposition, .inferredStoppedItself)
        XCTAssertEqual(recovered.terminalAt, restartTime)
        XCTAssertEqual(recovered.segmentsProduced, 2)
    }

    func testMultipleRolloversUpdateLastObservedAtAndIncrementSegmentsProduced() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        let record = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let sessionID = try XCTUnwrap(record).sessionID

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        let firstRollover = harness.clock.now().addingTimeInterval(300)
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 2 })
        await harness.engine.settled()

        let firstEntryRead = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let firstEntry = try XCTUnwrap(firstEntryRead)
        XCTAssertEqual(firstEntry.lastObservedAt, firstRollover)
        XCTAssertEqual(firstEntry.segmentsProduced, 1)

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        let secondRollover = harness.clock.now().addingTimeInterval(300)
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count == 3 })
        await harness.engine.settled()

        let secondEntryRead = await harness.storageActor.sessionHistoryEntry(
            sessionID: sessionID,
            asOf: harness.clock.now(),
            transactionClass: .captureSafety
        )
        let secondEntry = try XCTUnwrap(secondEntryRead)
        XCTAssertEqual(secondEntry.lastObservedAt, secondRollover)
        XCTAssertEqual(secondEntry.segmentsProduced, 2)

        harness.engine.stop(); await harness.engine.settled()
    }

    struct AudioSessionNotificationCase {
        let name: Notification.Name
        let reason: WatchCaptureTerminalReason
        let userInfo: [AnyHashable: Any]?
        let makesInputUnsuitable: Bool
    }


    // MARK: - start: the microphone first, an honest start, and leaving too soon

    func testRecoverySkipsFinishedFingerprintsWithoutLosingDuplicateDetectionOrRelayEvidence() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(fileWriter: writer)
        let start = harness.clock.now()
        let done = try await self.writeManifest(storage: harness.storage, startedAt: start, state: .delivered, sensors: [.audio])
        let dirty = try await self.writeManifest(
            storage: harness.storage, startedAt: start.addingTimeInterval(60), state: .persisted, sensors: [.audio]
        )
        try Data([1]).write(to: harness.storage.audioURL(directory: done))
        writer.fingerprintURLs.removeAll()
        let recovery = await harness.storageActor.scanForRecovery()
        XCTAssertEqual(recovery.entries.map(\.directoryURL), [dirty])
        XCTAssertFalse(writer.fingerprintURLs.contains(harness.storage.manifestURL(directory: done)))
        XCTAssertFalse(writer.fingerprintURLs.contains(harness.storage.audioURL(directory: done)))
        let relay = await harness.storageActor.scanCatalog(transactionClass: .maintenance)
        XCTAssertTrue(writer.fingerprintURLs.contains(harness.storage.audioURL(directory: done)))
        XCTAssertTrue(relay.entries.allSatisfy { $0.witness.hasCompleteSourceEvidence })
        let finished = try XCTUnwrap(relay.entries.first { $0.directoryURL == done })
        let url = harness.storage.manifestURL(directory: dirty)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["id"] = finished.manifest.id.uuidString
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let duplicates = await harness.storageActor.scanForRecovery()
        XCTAssertEqual(duplicates.rootState, .partial)
        XCTAssertTrue(duplicates.entries.isEmpty)
    }

    func testReserveListsOncePerDayAcrossMidnightAndMultipleDurations() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(fileWriter: writer)
        for (day, segment) in [("20261231", "235958_60"), ("20261231", "235959_5"), ("20270101", "000000_7")] {
            _ = try await harness.storageActor.prepareSegmentDirectory(day: day, segment: segment)
        }
        let before = writer.currentContentsCallCount
        let key = try await harness.storageActor.reserveSegment(day: "20261231", stem: "235958", wait: nil)
        XCTAssertEqual(key.day, "20270101")
        XCTAssertEqual(key.segment, "000001_1")
        XCTAssertEqual(writer.currentContentsCallCount - before, 2)
    }

    func testStartTimingPrefersCompletedOlderHistoryOverPartialDetailInEitherOrder() throws {
        let old = try JSONDecoder().decode(WatchCaptureStartTiming.self, from: Data(
            #"{"q":1,"m":2,"a":3,"s":4,"r":5,"l":6}"#.utf8
        ))
        let partial = WatchCaptureStartTiming(
            executorBeganMs: 1, sessionMintedMs: 2, audioSessionActiveMs: 3,
            locationReadyMs: 3, directoryReadyMs: 3, powerSampledMs: 3, storageWaitMs: 0, manifestWrittenMs: 4
        )
        XCTAssertEqual(WatchCaptureStartTiming.fuller(partial, old), old)
        XCTAssertEqual(WatchCaptureStartTiming.fuller(old, partial), old)
    }

    func testOwnerStartMintsCounterAndHistoryInOneTransactionBeforeTheMicrophone() async throws {
        let transactions = StorageTransactionCounter()
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(
            locationAuthorization: .denied, fileWriter: writer,
            storageSignposter: WatchStorageSignposter(sink: transactions)
        )
        var transactionsBeforeRecording: Int?
        harness.recorder.startObservation = { _, _ in
            transactionsBeforeRecording = transactions.count
            XCTAssertTrue(writer.fingerprintURLs.isEmpty)
            XCTAssertEqual(harness.locationProvider.authorizationReads, 1)
        }

        harness.engine.start(); await harness.engine.settled()

        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        // Mint, resolve and reserve the segment directory, then persist the first manifest.
        XCTAssertEqual(transactionsBeforeRecording, 3)
        let counter = await harness.storageActor.readSessionHistoryCounter()
        XCTAssertEqual(counter?.lifetimeSessionsStarted, 1)
        let rows = try await self.historyRows(in: harness)
        XCTAssertEqual(Set(rows.map(\.sessionID)).count, 1)
    }

    func testMintThatCannotWriteItsHistoryRowRevertsTheCounterAndNeverOpensTheMicrophone() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        writer.failAtomicReplace(at: harness.storage.paths.sessionHistoryURL(), ordinal: 1)

        harness.engine.start(); await harness.engine.settled()

        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
        XCTAssertEqual(
            harness.engine.ownerPresentation.status,
            .needsAttention(.unavailable(reason: SourceVocabulary.watchStatusSaveFailed))
        )
        let counterValue = await harness.storageActor.readSessionHistoryCounter()
        let counter = try XCTUnwrap(counterValue)
        XCTAssertEqual(counter.lifetimeSessionsStarted, 0)
        let rows = try await self.historyRows(in: harness)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
        XCTAssertFalse(harness.audioSession.setActiveCalls.contains(true))
    }

    func testOwnerStartPendingIsTrueOnlyUntilTheStartResolves() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        XCTAssertFalse(harness.engine.isOwnerStartPending)
        harness.engine.start()
        XCTAssertTrue(harness.engine.isOwnerStartPending)
        await harness.engine.settled()
        XCTAssertFalse(harness.engine.isOwnerStartPending)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
    }

    func testLeavingWhileTheStartIsQueuedSaysItDidNotStartAndRecordsNothing() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var live = 0
        harness.engine.onOwnerStartBecameLive = { live += 1 }

        harness.engine.start()
        XCTAssertTrue(harness.engine.cancelOwnerStartBecauseOwnerLeft())
        await harness.engine.settled()

        XCTAssertEqual(harness.engine.ownerPresentation.status, WatchCaptureEngine.ownerLeftBeforeMicrophoneStatus)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        let counter = await harness.storageActor.readSessionHistoryCounter()
        XCTAssertNil(counter)
        let rows = try await self.historyRows(in: harness)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
        XCTAssertFalse(harness.audioSession.setActiveCalls.contains(true))
        XCTAssertEqual(live, 0)
    }

    func testLeavingAfterTheMintBeforeTheMicrophoneEndsTheSessionAndSaysWhy() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .authorized, fileWriter: writer)
        let publications = self.capturePublications(in: harness)
        var live = 0
        harness.engine.onOwnerStartBecameLive = { live += 1 }
        let gate = WatchCaptureHoldGate()
        writer.writeDataGateURL = harness.storage.manifestURL(directory: self.initialDirectory(in: harness))
        writer.writeDataGateOrdinal = 1
        writer.writeDataGate = gate

        harness.engine.start()
        await self.waitForGate(gate)
        XCTAssertTrue(harness.engine.cancelOwnerStartBecauseOwnerLeft())
        writer.writeDataGateURL = nil
        writer.writeDataGateOrdinal = nil
        writer.writeDataGate = nil
        await gate.release()
        await harness.engine.settled()

        try await self.assertSupersededStartTerminal(
            in: harness,
            publications: publications,
            recorderStops: 0,
            audioWasActivated: true
        )
        XCTAssertEqual(harness.engine.ownerPresentation.status, WatchCaptureEngine.ownerLeftBeforeMicrophoneStatus)
        let rows = try await self.historyRows(in: harness)
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.startRefusalReason, .ownerLeftBeforeMicrophone)
        XCTAssertEqual(row.terminalReason, .ownerStopped)
        let counter = await harness.storageActor.readSessionHistoryCounter()
        XCTAssertEqual(counter?.lifetimeSessionsStarted, 1)
        XCTAssertEqual(live, 0)
    }

    func testLeavingCancelsNothingOnceRecordingOrWhileAPermissionPromptIsUp() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let running = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        var live = 0
        running.engine.onOwnerStartBecameLive = { live += 1 }
        let recordGate = WatchCaptureHoldGate()
        writer.atomicReplaceGateURL = running.storage.paths.sessionRecordURL()
        writer.atomicReplaceGate = recordGate
        running.engine.start()
        await self.waitForGate(recordGate)
        XCTAssertTrue(running.recorder.isRecording)
        XCTAssertTrue(running.engine.isOwnerStartPending)
        XCTAssertFalse(running.engine.cancelOwnerStartBecauseOwnerLeft())
        writer.atomicReplaceGateURL = nil
        writer.atomicReplaceGate = nil
        await recordGate.release()
        await running.engine.settled()
        XCTAssertTrue(running.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(live, 1)

        let prompting = try self.makeHarness(microphonePermission: .notDetermined, locationAuthorization: .denied)
        let gate = WatchCaptureHoldGate()
        prompting.recorder.requestPermissionGate = gate
        prompting.recorder.requestPermissionResult = .granted
        prompting.engine.start()
        await self.waitForGate(gate)
        XCTAssertFalse(prompting.engine.cancelOwnerStartBecauseOwnerLeft())
        await gate.release()
        await prompting.engine.settled()
        XCTAssertTrue(prompting.engine.ownerPresentation.isSessionRunning)
    }

    func testMicrophoneLiveSignalFiresOnceForAnOwnerStartAndNeverForRefusalsOrRollover() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        var live = 0
        harness.engine.onOwnerStartBecameLive = { live += 1 }
        harness.engine.start(); await harness.engine.settled()
        XCTAssertEqual(live, 1)
        let startsBeforeRollover = harness.recorder.startURLs.count
        harness.clock.advance(by: WatchCaptureTiming.segmentDurationSeconds)
        await self.drain(until: { harness.recorder.startURLs.count > startsBeforeRollover })
        await harness.engine.settled()
        XCTAssertEqual(live, 1)

        let denied = try self.makeHarness(audioPermission: false, locationAuthorization: .denied)
        var deniedLive = 0
        denied.engine.onOwnerStartBecameLive = { deniedLive += 1 }
        denied.engine.start(); await denied.engine.settled()
        XCTAssertEqual(deniedLive, 0)

        let armFailed = try self.makeHarness(locationAuthorization: .denied)
        armFailed.audioSession.activeErrors = [NSError(domain: "test", code: 1)]
        var armFailedLive = 0
        armFailed.engine.onOwnerStartBecameLive = { armFailedLive += 1 }
        armFailed.engine.start(); await armFailed.engine.settled()
        XCTAssertEqual(armFailedLive, 0)
        XCTAssertFalse(armFailed.engine.ownerPresentation.isSessionRunning)
    }

    func testStartTimingIsPersistedInOrderAndSurvivesTheSessionEnding() async throws {
        let ticks = MonotonicTicks()
        let harness = try self.makeHarness(locationAuthorization: .denied, monotonicSeconds: ticks.next)
        harness.engine.start(); await harness.engine.settled()

        let runningRows = try await self.historyRows(in: harness)
        let timing = try XCTUnwrap(runningRows.first?.startTiming)
        let steps = [
            timing.executorBeganMs, timing.sessionMintedMs, timing.audioSessionActiveMs,
            timing.locationReadyMs, timing.directoryReadyMs, timing.powerSampledMs,
            timing.manifestWrittenMs, timing.recordingMs, timing.runningMs,
        ]
        XCTAssertTrue(steps.allSatisfy { $0 != nil })
        XCTAssertEqual(timing.storageWaitMs, 3) // One injected millisecond per acquisition.
        XCTAssertTrue(timing.exportText.contains("storageWait="))
        let values = steps.compactMap { $0 }
        XCTAssertEqual(values, values.sorted())

        harness.engine.stop(); await harness.engine.settled()
        let endedRows = try await self.historyRows(in: harness)
        XCTAssertNotNil(endedRows.first?.terminalAt)
        XCTAssertEqual(endedRows.first?.startTiming, timing)
    }

    func testCounterThatCannotBeWrittenNeverOpensTheMicrophoneOrWritesARow() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        writer.failAtomicReplace(at: harness.storage.paths.sessionHistoryCounterURL(), ordinal: 1)

        harness.engine.start(); await harness.engine.settled()

        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.engine.ownerPresentation.persistenceAdvisory, .sessionRecordWriteFailed)
        let rows = try await self.historyRows(in: harness)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
    }

    func testAStartTappedWhileTheLastSessionIsStillStoppingSaysStartingThenRuns() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        var live = 0
        harness.engine.onOwnerStartBecameLive = { live += 1 }
        harness.engine.start(); await harness.engine.settled()
        let gate = WatchCaptureHoldGate()
        writer.atomicReplaceGateURL = harness.storage.paths.sessionRecordURL()
        writer.atomicReplaceGate = gate

        harness.engine.stop()
        await self.waitForGate(gate)
        harness.engine.start()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .enrolling)
        XCTAssertTrue(harness.engine.isOwnerStartPending)
        writer.atomicReplaceGateURL = nil
        writer.atomicReplaceGate = nil
        await gate.release()
        await harness.engine.settled()

        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(live, 2)
    }

    func testLeavingWithAStartQueuedBehindAStoppingSessionSaysItDidNotStart() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        harness.engine.start(); await harness.engine.settled()
        let stoppedSessionRow = try await self.historyRows(in: harness).first
        let gate = WatchCaptureHoldGate()
        writer.atomicReplaceGateURL = harness.storage.paths.sessionRecordURL()
        writer.atomicReplaceGate = gate

        harness.engine.stop()
        await self.waitForGate(gate)
        harness.engine.start()
        XCTAssertTrue(harness.engine.cancelOwnerStartBecauseOwnerLeft())
        writer.atomicReplaceGateURL = nil
        writer.atomicReplaceGate = nil
        await gate.release()
        await harness.engine.settled()

        XCTAssertEqual(harness.engine.ownerPresentation.status, WatchCaptureEngine.ownerLeftBeforeMicrophoneStatus)
        let rows = try await self.historyRows(in: harness)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.sessionID, stoppedSessionRow?.sessionID)
        // The session the owner stopped did not fail to start.
        XCTAssertNil(rows.first?.startRefusalReason)
        let counter = await harness.storageActor.readSessionHistoryCounter()
        XCTAssertEqual(counter?.lifetimeSessionsStarted, 1)
    }

    func testAStopThatCoalescesStillResolvesTheStartItRemoved() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        harness.engine.start(); await harness.engine.settled()
        let gate = WatchCaptureHoldGate()
        writer.atomicReplaceGateURL = harness.storage.paths.sessionRecordURL()
        writer.atomicReplaceGate = gate

        harness.engine.stop()
        await self.waitForGate(gate)
        harness.engine.start()
        harness.engine.stop()
        XCTAssertFalse(harness.engine.isOwnerStartPending)
        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
        writer.atomicReplaceGateURL = nil
        writer.atomicReplaceGate = nil
        await gate.release()
        await harness.engine.settled()
        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
    }

    func testReconcileDoesNotOverwriteTheDidNotStartMessage() async throws {
        let harness = try self.makeHarness(locationAuthorization: .denied)
        harness.engine.start(); await harness.engine.settled()
        harness.engine.stop(); await harness.engine.settled()

        harness.engine.reconcileOnLaunch()
        harness.engine.start()
        XCTAssertTrue(harness.engine.cancelOwnerStartBecauseOwnerLeft())
        await harness.engine.settled()

        XCTAssertEqual(harness.engine.ownerPresentation.status, WatchCaptureEngine.ownerLeftBeforeMicrophoneStatus)
    }

    func testOnlyLeavingMarksARowAndTheMarkDoesNotOutliveItsStart() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        harness.engine.start()
        XCTAssertTrue(harness.engine.cancelOwnerStartBecauseOwnerLeft())
        await harness.engine.settled()

        let gate = WatchCaptureHoldGate()
        writer.writeDataGateURL = harness.storage.manifestURL(directory: self.initialDirectory(in: harness))
        writer.writeDataGateOrdinal = 1
        writer.writeDataGate = gate
        harness.engine.start()
        await self.waitForGate(gate)
        harness.engine.stop()
        writer.writeDataGateURL = nil
        writer.writeDataGateOrdinal = nil
        writer.writeDataGate = nil
        await gate.release()
        await harness.engine.settled()

        let rows = try await self.historyRows(in: harness)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.terminalReason, .ownerStopped)
        XCTAssertNil(rows.first?.startRefusalReason)
        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
    }

    func testLeavingAfterTappingStartingDoesNotRelabelTheCancel() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        let gate = WatchCaptureHoldGate()
        writer.writeDataGateURL = harness.storage.manifestURL(directory: self.initialDirectory(in: harness))
        writer.writeDataGateOrdinal = 1
        writer.writeDataGate = gate

        harness.engine.start()
        await self.waitForGate(gate)
        harness.engine.stop()
        XCTAssertFalse(harness.engine.isOwnerStartPending)
        XCTAssertFalse(harness.engine.cancelOwnerStartBecauseOwnerLeft())
        writer.writeDataGateURL = nil
        writer.writeDataGateOrdinal = nil
        writer.writeDataGate = nil
        await gate.release()
        await harness.engine.settled()

        XCTAssertEqual(harness.engine.ownerPresentation.status, .off)
        let rows = try await self.historyRows(in: harness)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.startRefusalReason)
    }

    func testLeavingWhileTheMintIsInFlightStillSaysWhyOnTheMintedSession() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        let gate = WatchCaptureHoldGate()
        writer.atomicReplaceGateURL = harness.storage.paths.sessionHistoryURL()
        writer.atomicReplaceGate = gate

        harness.engine.start()
        await self.waitForGate(gate)
        XCTAssertTrue(harness.engine.cancelOwnerStartBecauseOwnerLeft())
        writer.atomicReplaceGateURL = nil
        writer.atomicReplaceGate = nil
        await gate.release()
        await harness.engine.settled()

        XCTAssertEqual(harness.engine.ownerPresentation.status, WatchCaptureEngine.ownerLeftBeforeMicrophoneStatus)
        let rows = try await self.historyRows(in: harness)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.startRefusalReason, .ownerLeftBeforeMicrophone)
        XCTAssertEqual(rows.first?.terminalReason, .ownerStopped)
        let counter = await harness.storageActor.readSessionHistoryCounter()
        XCTAssertEqual(counter?.lifetimeSessionsStarted, 1)
        XCTAssertTrue(harness.recorder.startURLs.isEmpty)
    }

    func testMicrophoneLiveSignalStaysSilentWhenTheStartIsCancelledAfterRecordingBegan() async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        var live = 0
        harness.engine.onOwnerStartBecameLive = { live += 1 }
        let gate = WatchCaptureHoldGate()
        writer.atomicReplaceGateURL = harness.storage.paths.sessionRecordURL()
        writer.atomicReplaceGate = gate

        harness.engine.start()
        await self.waitForGate(gate)
        XCTAssertTrue(harness.recorder.isRecording)
        harness.engine.stop()
        writer.atomicReplaceGateURL = nil
        writer.atomicReplaceGate = nil
        await gate.release()
        await harness.engine.settled()

        XCTAssertEqual(live, 0)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
    }

    private func historyRows(in harness: Harness) async throws -> [WatchCaptureSessionHistoryEntry] {
        let result = await harness.storageActor.readSessionHistory(asOf: harness.clock.now())
        guard case let .available(rows) = result else {
            XCTFail("session history unreadable: \(result)")
            return []
        }
        return rows
    }

    fileprivate struct Harness {
        let engine: WatchCaptureEngine
        let recorder: MockWatchAudioRecorder
        let audioSession: MockWatchAudioSession
        let locationProvider: MockWatchLocationProvider
        let storage: WatchCaptureTestStorage
        let storageActor: WatchCaptureStorageActor
        let clock: MockObserverClock
        let audioProbe: MockWatchAudioProbe
        let notificationCenter: NotificationCenter
    }

    var audioSessionNotificationCases: [AudioSessionNotificationCase] {
        [
            .init(
                name: AVAudioSession.mediaServicesWereLostNotification,
                reason: .audioMediaServicesLost,
                userInfo: nil,
                makesInputUnsuitable: false
            ),
            .init(
                name: AVAudioSession.mediaServicesWereResetNotification,
                reason: .audioMediaServicesReset,
                userInfo: nil,
                makesInputUnsuitable: false
            ),
            .init(
                name: AVAudioSession.routeChangeNotification,
                reason: .audioRouteUnavailable,
                userInfo: nil,
                makesInputUnsuitable: true
            ),
        ]
    }

    var delayedAudioSessionNotificationCases: [AudioSessionNotificationCase] {
        self.audioSessionNotificationCases + [
            .init(
                name: AVAudioSession.interruptionNotification,
                reason: .audioInterrupted,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                ],
                makesInputUnsuitable: false
            ),
        ]
    }

    fileprivate struct ProductionAudioHarness {
        let engine: WatchCaptureEngine
        let recorder: LiveWatchAudioRecorder
        let recorders: ProductionRecorderStore
        let audioSession: MockWatchAudioSession
        let locationProvider: MockWatchLocationProvider
        let storage: WatchCaptureTestStorage
        let storageActor: WatchCaptureStorageActor
        let clock: MockObserverClock
        let retentionClock: FakeWatchAudioRecorderRetentionClock
        let audioProbe: MockWatchAudioProbe
        let deliveries: TerminalDeliveryProbe
    }

    fileprivate func makeProductionAudioHarness(
        terminalHandoffGate: WatchCaptureHoldGate? = nil,
        synchronousTerminalHandoff: Bool = false
    ) throws -> ProductionAudioHarness {
        let recorders = ProductionRecorderStore()
        let deliveries = TerminalDeliveryProbe()
        let retentionClock = FakeWatchAudioRecorderRetentionClock()
        let recorder = LiveWatchAudioRecorder(
            recorderFactory: { url, settings in
                try recorders.makeRecorder(url: url, settings: settings)
            },
            microphonePermissionProvider: { .granted },
            retentionClock: retentionClock,
            terminalHandoff: { operation in
                if synchronousTerminalHandoff {
                    MainActor.assumeIsolated {
                        deliveries.count += 1
                        operation()
                    }
                    return
                }
                Task { @MainActor in
                    if let terminalHandoffGate {
                        await terminalHandoffGate.suspend()
                    }
                    deliveries.count += 1
                    operation()
                }
            }
        )
        let audioSession = MockWatchAudioSession()
        let locationProvider = MockWatchLocationProvider(authorizationStatus: .denied)
        let rootURL = self.tempDirectory
            .appendingPathComponent("ProductionAudioHarness-\(UUID().uuidString)", isDirectory: true)
        let storage = try WatchCaptureTestStorage(rootURL: rootURL)
        let clock = MockObserverClock(now: Date(timeIntervalSince1970: 1_713_624_000))
        let audioProbe = MockWatchAudioProbe()
        let storageActor = WatchCaptureStorageActor(
            paths: storage.paths,
            fileWriter: storage.fileWriter,
            audioProbe: audioProbe
        )
        let engine = WatchCaptureEngine(
            audioRecorder: recorder,
            audioSession: audioSession,
            locationProvider: locationProvider,
            paths: storage.paths,
            storageActor: storageActor,
            clock: clock,
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider(),
            notificationCenter: NotificationCenter()
        )
        return ProductionAudioHarness(
            engine: engine,
            recorder: recorder,
            recorders: recorders,
            audioSession: audioSession,
            locationProvider: locationProvider,
            storage: storage,
            storageActor: storageActor,
            clock: clock,
            retentionClock: retentionClock,
            audioProbe: audioProbe,
            deliveries: deliveries
        )
    }

    fileprivate func rolloverProductionRecorderPair(
        in harness: ProductionAudioHarness
    ) async throws -> (predecessor: WeakRecorderHandle, successor: WeakRecorderHandle) {
        harness.engine.start()
        await harness.engine.settled()
        let predecessor = try XCTUnwrap(harness.recorders.latest)
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })
        harness.clock.advance(by: WatchCaptureTiming.segmentDurationSeconds)
        await self.drain(until: { harness.recorders.count == 2 })
        await harness.engine.settled()
        return (predecessor, try XCTUnwrap(harness.recorders.latest))
    }

    fileprivate func assertDelayedFormerSessionCallbackIsInert(
        in harness: ProductionAudioHarness,
        former: WeakRecorderHandle,
        successor: WeakRecorderHandle,
        deliver: @MainActor (WeakRecorderHandle) -> Void
    ) async throws {
        let formerSource = try XCTUnwrap(former.forwarder).source
        let successorSource = try XCTUnwrap(successor.forwarder).source
        XCTAssertNotEqual(formerSource.sessionID, successorSource.sessionID)

        let recordBeforeValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let recordBefore = try XCTUnwrap(recordBeforeValue)
        let storageInventoryBefore = try self.storageInventory(in: harness.storage)
        let presentationBefore = harness.engine.ownerPresentation
        let formerTelemetryBefore = former.telemetry.snapshot
        let successorTelemetryBefore = successor.telemetry.snapshot
        XCTAssertTrue(successorTelemetryBefore.isRecording)
        let deliveriesBefore = harness.deliveries.count
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        harness.engine.onPresentationChanged = { publications.presentations.append($0) }

        deliver(former)
        await self.drain(until: { harness.deliveries.count == deliveriesBefore + 1 })
        await harness.engine.settled()

        let recordAfterValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let recordAfter = try XCTUnwrap(recordAfterValue)
        XCTAssertEqual(recordAfter, recordBefore)
        XCTAssertEqual(try self.storageInventory(in: harness.storage), storageInventoryBefore)
        XCTAssertEqual(harness.engine.ownerPresentation, presentationBefore)
        XCTAssertTrue(publications.statuses.isEmpty)
        XCTAssertTrue(publications.presentations.isEmpty)
        XCTAssertEqual(successor.telemetry.snapshot, successorTelemetryBefore)
        XCTAssertTrue(successor.telemetry.isRecording)
        XCTAssertEqual(former.telemetry.stopCallCount, formerTelemetryBefore.stopCallCount)
        XCTAssertEqual(former.telemetry.recordCallCount, formerTelemetryBefore.recordCallCount)
        XCTAssertEqual(former.telemetry.reportedCurrentTime, formerTelemetryBefore.reportedCurrentTime)
        XCTAssertEqual(former.telemetry.isRecording, formerTelemetryBefore.isRecording)
        XCTAssertEqual(former.telemetry.deliveredCallbackCount, formerTelemetryBefore.deliveredCallbackCount + 1)
        await self.drain(until: { former.isReleased })
    }

    fileprivate func assertDelayedRolloverPredecessorCallbackIsInert(
        in harness: ProductionAudioHarness,
        pair: (predecessor: WeakRecorderHandle, successor: WeakRecorderHandle),
        deliver: @MainActor (WeakRecorderHandle) -> Void
    ) async throws {
        let predecessorSource = try XCTUnwrap(pair.predecessor.forwarder).source
        let successorSource = try XCTUnwrap(pair.successor.forwarder).source
        XCTAssertEqual(predecessorSource.sessionID, successorSource.sessionID)
        XCTAssertNotNil(predecessorSource.enrollment)
        XCTAssertNotNil(successorSource.enrollment)
        XCTAssertNotEqual(predecessorSource.enrollment, successorSource.enrollment)

        let recordBeforeValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let recordBefore = try XCTUnwrap(recordBeforeValue)
        let storageInventoryBefore = try self.storageInventory(in: harness.storage)
        let presentationBefore = harness.engine.ownerPresentation
        let predecessorTelemetryBefore = pair.predecessor.telemetry.snapshot
        let successorTelemetryBefore = pair.successor.telemetry.snapshot
        XCTAssertTrue(successorTelemetryBefore.isRecording)
        let deliveriesBefore = harness.deliveries.count
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        harness.engine.onPresentationChanged = { publications.presentations.append($0) }

        deliver(pair.predecessor)
        await self.drain(until: { harness.deliveries.count == deliveriesBefore + 1 })
        await harness.engine.settled()

        let recordAfterValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let recordAfter = try XCTUnwrap(recordAfterValue)
        let storageInventoryAfter = try self.storageInventory(in: harness.storage)
        XCTAssertEqual(recordAfter, recordBefore)
        XCTAssertEqual(storageInventoryAfter, storageInventoryBefore)
        XCTAssertEqual(harness.engine.ownerPresentation, presentationBefore)
        XCTAssertTrue(publications.statuses.isEmpty)
        XCTAssertTrue(publications.presentations.isEmpty)
        XCTAssertEqual(pair.successor.telemetry.snapshot, successorTelemetryBefore)
        XCTAssertTrue(pair.successor.telemetry.isRecording)
        XCTAssertEqual(pair.successor.telemetry.stopCallCount, 0)
        XCTAssertNil(recordAfter.terminalReason)
        XCTAssertEqual(pair.predecessor.telemetry.stopCallCount, predecessorTelemetryBefore.stopCallCount)
        XCTAssertEqual(pair.predecessor.telemetry.recordCallCount, predecessorTelemetryBefore.recordCallCount)
        XCTAssertEqual(pair.predecessor.telemetry.reportedCurrentTime, predecessorTelemetryBefore.reportedCurrentTime)
        XCTAssertEqual(pair.predecessor.telemetry.isRecording, predecessorTelemetryBefore.isRecording)
        XCTAssertEqual(
            pair.predecessor.telemetry.deliveredCallbackCount,
            predecessorTelemetryBefore.deliveredCallbackCount + 1
        )
        await self.drain(until: { pair.predecessor.isReleased })
    }

    fileprivate func storageInventory(in storage: WatchCaptureTestStorage) throws -> WatchCaptureStorageInventory {
        let rootURL = storage.rootURL
        let fileManager = FileManager.default

        func inventory(in directory: URL) throws -> [WatchCaptureStorageInventory.Entry] {
            // No skip options: the acceptance claim is a FULL byte-for-byte storage/media
            // inventory, so hidden files are enumerated too and any storage mutation is
            // observable. Omitting them would let a hidden-file change pass as unchanged.
            let children = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            )
            .sorted { $0.path < $1.path }
            var entries: [WatchCaptureStorageInventory.Entry] = []
            for child in children {
                let relativePath = child.path.replacingOccurrences(of: rootURL.path + "/", with: "")
                if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    entries.append(.init(relativePath: relativePath, isDirectory: true, contents: nil))
                    entries += try inventory(in: child)
                } else {
                    entries.append(.init(
                        relativePath: relativePath,
                        isDirectory: false,
                        contents: try Data(contentsOf: child)
                    ))
                }
            }
            return entries
        }

        return WatchCaptureStorageInventory(entries: try inventory(in: rootURL))
    }

    func oneShotStatusAction(
        phase: WatchStatusContext.Phase,
        occurrence: Int,
        when predicate: @escaping @MainActor () -> Bool = { true },
        action: @escaping @MainActor () -> Void
    ) -> @MainActor (WatchStatusContext) -> Void {
        var matches = 0
        var isArmed = true
        return { status in
            guard isArmed, status.phase == phase, predicate() else { return }
            matches += 1
            guard matches == occurrence else { return }
            isArmed = false
            action()
        }
    }

    func oneShotPresentationAction(
        occurrence: Int,
        when predicate: @escaping @MainActor (WatchCaptureOwnerPresentation) -> Bool,
        action: @escaping @MainActor () -> Void
    ) -> @MainActor @Sendable (WatchCaptureOwnerPresentation) -> Void {
        var matches = 0
        var isArmed = true
        return { presentation in
            guard isArmed, predicate(presentation) else { return }
            matches += 1
            guard matches == occurrence else { return }
            isArmed = false
            action()
        }
    }

    fileprivate func assertOwnerStoppedTerminal(in harness: Harness, recorderStops: Int) async throws {
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.state, .terminal)
        XCTAssertEqual(record.terminalReason, .ownerStopped)
        XCTAssertEqual(record.terminalDisposition, .ownerStopped)
        XCTAssertEqual(harness.recorder.stopCallCount, recorderStops)
        XCTAssertFalse(harness.recorder.isRecording)
        XCTAssertEqual(harness.audioSession.setActiveCalls.filter { !$0 }.count, 1)
        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
    }

    fileprivate func assertDetectedTerminalOnce(
        in harness: Harness,
        reason: WatchCaptureTerminalReason,
        recorderStops: Int
    ) async throws {
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.state, .terminal)
        XCTAssertEqual(record.terminalReason, reason)
        XCTAssertEqual(record.terminalDisposition, .detectedStoppedItself)
        XCTAssertEqual(harness.recorder.stopCallCount, recorderStops)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
    }

    fileprivate func assertSupersededStartTerminal(
        in harness: Harness,
        publications: WatchCapturePublicationRecord,
        recorderStops: Int,
        audioWasActivated: Bool
    ) async throws {
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.state, .terminal)
        XCTAssertEqual(record.terminalReason, .ownerStopped)
        XCTAssertEqual(record.terminalDisposition, .ownerStopped)
        XCTAssertNotNil(record.terminalAt)
        XCTAssertEqual(harness.recorder.stopCallCount, recorderStops)
        XCTAssertFalse(harness.recorder.isRecording)
        XCTAssertEqual(harness.audioSession.setActiveCalls.contains(true), audioWasActivated)
        XCTAssertEqual(harness.audioSession.setActiveCalls.filter { !$0 }.count, audioWasActivated ? 1 : 0)
        XCTAssertEqual(harness.locationProvider.startCallCount, audioWasActivated ? 1 : 0)
        XCTAssertEqual(harness.locationProvider.stopCallCount, 1)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(self.pendingSleeperCount(in: harness.clock), 0)
        XCTAssertFalse(publications.statuses.contains { $0.phase == .observing })
        XCTAssertFalse(publications.presentations.contains { $0.status == .active && $0.isSessionRunning })
    }

    fileprivate func capturePublications(in harness: Harness) -> WatchCapturePublicationRecord {
        let publications = WatchCapturePublicationRecord()
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        harness.engine.onPresentationChanged = { publications.presentations.append($0) }
        return publications
    }

    func assertStaleReconcileMaintenancePublicationIsSuppressed(
        rewriteFails: Bool,
        partialCatalog: Bool,
        startAdmittedDuringReadiness: Bool = false
    ) async throws {
        let writer = FailingWatchFileWriter(failAppend: false)
        let harness = try self.makeHarness(locationAuthorization: .denied, fileWriter: writer)
        let finalizedDirectory = try await self.writeManifest(
            storage: harness.storage,
            startedAt: harness.clock.now().addingTimeInterval(-WatchCaptureTiming.segmentDurationSeconds),
            state: .finalized,
            sensors: [.audio]
        )
        let finalizedManifestURL = harness.storage.manifestURL(directory: finalizedDirectory)
        let finalizedManifest = try XCTUnwrap(self.readManifestSynchronously(at: finalizedManifestURL))
        if rewriteFails {
            writer.failWriteData(at: finalizedManifestURL, ordinal: 2)
        }
        if partialCatalog {
            try Data("malformed day".utf8).write(
                to: harness.storage.rootURL.appendingPathComponent("malformed-day"),
                options: .atomic
            )
        }

        let prior = WatchCaptureSessionRecord(
            sessionID: "reconcile-prior",
            startedAt: harness.clock.now().addingTimeInterval(-30),
            state: .active,
            terminalReason: nil,
            terminalDisposition: nil,
            terminalAt: nil
        )
        try await harness.storageActor.writeSessionRecord(prior, transactionClass: .captureSafety)

        let publications = WatchCapturePublicationRecord()
        var diagnosticsRefreshCount = 0
        harness.engine.onDiagnosticsRefreshRequested = { diagnosticsRefreshCount += 1 }
        harness.engine.onPublishStatus = { publications.statuses.append($0) }
        harness.engine.onPresentationChanged = { publications.presentations.append($0) }

        let readinessHold = WatchCaptureHoldGate()
        if startAdmittedDuringReadiness {
            writer.atomicReplaceGateURL = harness.storage.paths.sessionHistoryURL()
            writer.atomicReplaceGate = readinessHold
        }
        let maintenanceHold = WatchCaptureHoldGate()
        writer.writeDataGateURL = finalizedManifestURL
        writer.writeDataGateOrdinal = 2
        writer.writeDataGate = maintenanceHold

        harness.engine.reconcileOnLaunch()
        if startAdmittedDuringReadiness {
            await self.waitForGate(readinessHold)
            harness.engine.start()
            XCTAssertEqual(harness.engine.ownerPresentation.status, .enrolling)
            writer.atomicReplaceGateURL = nil
            writer.atomicReplaceGate = nil
            await readinessHold.release()
        }
        await self.waitForGate(maintenanceHold)

        writer.writeDataGateURL = nil
        writer.writeDataGateOrdinal = nil
        writer.writeDataGate = nil
        if !startAdmittedDuringReadiness {
            harness.engine.start()
            XCTAssertEqual(harness.engine.ownerPresentation.status, .enrolling)
        }
        publications.statuses.removeAll()
        publications.presentations.removeAll()
        diagnosticsRefreshCount = 0
        await maintenanceHold.release()
        await harness.engine.settled()

        let currentRecordValue = try await harness.storageActor.readSessionRecord(
            transactionClass: .captureSafety
        )
        let currentRecord = try XCTUnwrap(currentRecordValue)
        XCTAssertNotEqual(currentRecord.sessionID, prior.sessionID)
        XCTAssertEqual(currentRecord.state, .active)
        XCTAssertNil(currentRecord.terminalReason)
        XCTAssertNil(currentRecord.terminalDisposition)
        XCTAssertEqual(harness.engine.ownerPresentation.status, .active)
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertNil(harness.engine.ownerPresentation.terminalReason)
        XCTAssertNil(harness.engine.ownerPresentation.terminalDisposition)

        XCTAssertEqual(diagnosticsRefreshCount, 1)
        XCTAssertFalse(publications.statuses.contains {
            $0.sessionID == prior.sessionID || $0.audioTerminalReason != nil
        })
        XCTAssertFalse(publications.presentations.contains {
            $0.terminalReason != nil || $0.terminalDisposition != nil
        })
        XCTAssertTrue(publications.statuses.contains {
            $0.sessionID == currentRecord.sessionID && $0.phase == .observing
        })

        let catalog = await harness.storageActor.scanCatalog(transactionClass: .maintenance)
        let reconciledManifest = try XCTUnwrap(
            catalog.entries.first { $0.manifest.id == finalizedManifest.id }?.manifest
        )
        XCTAssertEqual(reconciledManifest.state, rewriteFails ? .finalized : .queued)
        XCTAssertEqual(
            catalog.entries.filter { $0.manifest.state == .queued }.count,
            rewriteFails ? 0 : 1
        )
        XCTAssertEqual(catalog.rootState, partialCatalog ? .partial : .complete)
    }

    func testEnginePowerSamplingPopulatesSegmentManifestAtCreation() async throws {
        let env = MockWatchRelayDiagnosticsEnvironmentProvider()
        env.defaultPowerSample = WatchSegmentPowerSample(
            level: .available(0.82),
            state: .available("unplugged"),
            lowPowerModeEnabled: true
        )
        let harness = try self.makeHarness(locationAuthorization: .denied, environmentProvider: env)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } })

        let catalog = await harness.storageActor.scanCatalog(transactionClass: .captureSafety)
        let manifest = try XCTUnwrap(catalog.entries.first?.manifest)
        XCTAssertEqual(manifest.batteryLevel, 0.82)
        XCTAssertEqual(manifest.batteryState, "unplugged")
        XCTAssertEqual(manifest.lowPowerMode, true)
        XCTAssertNotNil(manifest.powerSampledAt)

        harness.engine.stop(); await harness.engine.settled()
    }

    func testEnginePowerSamplingThrowDoesNotFailSegmentOpen() async throws {
        let env = MockWatchRelayDiagnosticsEnvironmentProvider()
        env.shouldThrowOnSample = true
        let harness = try self.makeHarness(locationAuthorization: .denied, environmentProvider: env)
        var statuses: [WatchStatusContext] = []
        harness.engine.onPublishStatus = { statuses.append($0) }

        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { statuses.contains { $0.phase == .observing } })

        let catalog = await harness.storageActor.scanCatalog(transactionClass: .captureSafety)
        let manifest = try XCTUnwrap(catalog.entries.first?.manifest)
        XCTAssertNil(manifest.batteryLevel)
        XCTAssertNil(manifest.batteryState)
        XCTAssertNil(manifest.lowPowerMode)
        XCTAssertNotNil(manifest.powerSampledAt)

        harness.engine.stop(); await harness.engine.settled()
    }

    func testTwoSegmentsInOneSessionSamplePowerIndependentlyAtEachSegmentOpen() async throws {
        let env = MockWatchRelayDiagnosticsEnvironmentProvider()
        env.queuedPowerSamples = [
            WatchSegmentPowerSample(level: .available(0.80), state: .available("unplugged"), lowPowerModeEnabled: false),
            WatchSegmentPowerSample(level: .available(0.70), state: .available("unplugged"), lowPowerModeEnabled: true),
        ]
        let harness = try self.makeHarness(locationAuthorization: .denied, environmentProvider: env)
        harness.engine.start(); await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 2 })

        harness.clock.advance(by: 300)
        await self.drain(until: {
            let manifests = await self.catalogEntries(for: harness.storage).map(\.manifest)
            return harness.recorder.startURLs.count == 2
                && manifests.contains { $0.state == .queued }
                && manifests.contains { $0.state == .persisted }
        })

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(harness.recorder.startURLs.count, 2)
        let sorted = entries.sorted { $0.manifest.startedAt < $1.manifest.startedAt }
        XCTAssertEqual(sorted[0].manifest.batteryLevel, 0.80)
        XCTAssertEqual(sorted[0].manifest.lowPowerMode, false)
        XCTAssertEqual(sorted[1].manifest.batteryLevel, 0.70)
        XCTAssertEqual(sorted[1].manifest.lowPowerMode, true)
        let firstSampledAt = try XCTUnwrap(sorted[0].manifest.powerSampledAt)
        let secondSampledAt = try XCTUnwrap(sorted[1].manifest.powerSampledAt)
        XCTAssertNotEqual(firstSampledAt, secondSampledAt)

        for entry in sorted {
            let manifest = entry.manifest
            let sampledAt = try XCTUnwrap(manifest.powerSampledAt)
            let maxDuration = max(manifest.duration, 0)
            XCTAssertGreaterThanOrEqual(sampledAt, manifest.startedAt)
            XCTAssertLessThanOrEqual(sampledAt, manifest.startedAt.addingTimeInterval(maxDuration))
        }

        harness.engine.stop(); await harness.engine.settled()
    }

    func testRecoverUncleanPreservesCaptureWindowPowerWithoutRestampingAtRecoveryTime() async throws {
        let env = MockWatchRelayDiagnosticsEnvironmentProvider()
        env.defaultPowerSample = WatchSegmentPowerSample(
            level: .available(0.55),
            state: .available("charging"),
            lowPowerModeEnabled: false
        )
        let harness = try self.makeHarness(locationAuthorization: .denied, environmentProvider: env)
        let captureDate = Date(timeIntervalSince1970: 1_713_624_000)
        let day = harness.storage.dayString(for: captureDate)
        let segment = harness.storage.provisionalSegmentString(for: captureDate)
        let directory = try await harness.storageActor.prepareSegmentDirectory(day: day, segment: segment)
        let manifest = WatchSegmentManifest(
            id: UUID(),
            day: day,
            segment: segment,
            startedAt: captureDate,
            duration: 0,
            sensors: [.audio],
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .persisted,
            failureReason: nil,
            deliveredAt: nil,
            batteryLevel: 0.88,
            batteryState: "unplugged",
            lowPowerMode: true,
            powerSampledAt: captureDate
        )
        try await harness.storageActor.writeManifest(manifest, ensuringDirectory: false, transactionClass: .captureSafety)
        let audioURL = harness.storage.audioURL(directory: directory)
        try Data("audio".utf8).write(to: audioURL)
        await harness.audioProbe.setDuration(30, forPath: audioURL.path)

        // recoverUnclean preserves capture-window power recorded at segment open
        // rather than restamping with recovery-time power readings, providing the journal
        // with an uncorrupted distinguishing signal for when capture actually occurred.
        // The journal signal is `power_sampled_at` inside `[started_at, started_at+duration_s]`;
        // a leftover with no capture-window sample is indistinguishable from a pre-feature sender
        // on the journal event; watch record `partial`/`lost` can tell.
        harness.engine.reconcileOnLaunch(); await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let recovered = try XCTUnwrap(entries.first?.manifest)
        XCTAssertEqual(recovered.state, WatchSegmentState.queued)
        XCTAssertEqual(recovered.batteryLevel, 0.88)
        XCTAssertEqual(recovered.batteryState, "unplugged")
        XCTAssertEqual(recovered.lowPowerMode, true)
        XCTAssertEqual(recovered.powerSampledAt, captureDate)
        XCTAssertEqual(env.sampleCount, 0)
    }

    func testRepeatedHourFinalizeBumpsTakenStem() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-10-25T01:30:00.000Z"))
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: zone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        let plantedDir = harness.storage.segmentDirectoryURL(day: "20261025", segment: "023000_300")
        try await harness.storage.fileWriter.createDirectory(at: plantedDir)
        let markerURL = plantedDir.appendingPathComponent("marker.txt")
        let markerData = Data("planted-marker-repeated-hour".utf8)
        try await harness.storage.fileWriter.writeData(markerData, to: markerURL, options: .atomic)

        harness.engine.start()
        await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 2 })
        await harness.engine.settled()

        let readMarkerData = try await harness.storage.fileWriter.readData(from: markerURL)
        XCTAssertEqual(readMarkerData, markerData)

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first { $0.manifest.startedAt == openInstant })
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertEqual(entry.manifest.segment, "023001_300")
        XCTAssertEqual(entry.manifest.day, "20261025")
        XCTAssertEqual(entry.manifest.tz, "Europe/Berlin")
        XCTAssertEqual(entry.manifest.utcOffsetSeconds, 3600)
        XCTAssertEqual(entry.directoryURL.lastPathComponent, "023001_300")
        XCTAssertEqual(entry.directoryURL.deletingLastPathComponent().lastPathComponent, "20261025")
    }

    func testRepeatedHourRolloverBumpsAndRecoveryKeepsPlantedStem() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-10-25T01:25:00.000Z"))
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: zone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )
        harness.engine.start()
        await harness.engine.settled()

        let plantedDir = harness.storage.segmentDirectoryURL(day: "20261025", segment: "023000_1")
        try await harness.storage.fileWriter.createDirectory(at: plantedDir)
        let markerURL = plantedDir.appendingPathComponent("marker.txt")
        let markerData = Data("planted-persisted-marker".utf8)
        try await harness.storage.fileWriter.writeData(markerData, to: markerURL, options: .atomic)
        let plantedAudioURL = harness.storage.audioURL(directory: plantedDir)
        try await harness.storage.fileWriter.writeData(Data("audio-bytes".utf8), to: plantedAudioURL, options: .atomic)
        await harness.audioProbe.setDuration(300, forPath: plantedAudioURL.path)

        let plantedStartedAt = openInstant.addingTimeInterval(300)
        let plantedManifest = WatchSegmentManifest(
            id: UUID(),
            day: "20261025",
            segment: "023000_1",
            startedAt: plantedStartedAt,
            duration: 0,
            sensors: [.audio],
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .persisted,
            tz: "Europe/Berlin",
            utcOffsetSeconds: 7200,
            zoneSnapshotRecorded: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(plantedManifest)
        try await harness.storage.fileWriter.writeData(
            manifestData,
            to: harness.storage.manifestURL(directory: plantedDir),
            options: .atomic
        )

        await self.drain(until: { harness.clock.hasSleeper(at: plantedStartedAt) })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 2 })
        await harness.engine.settled()
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertNil(harness.engine.ownerPresentation.terminalReason)

        let readMarkerData = try await harness.storage.fileWriter.readData(from: markerURL)
        XCTAssertEqual(readMarkerData, markerData)

        await self.drain(until: { harness.clock.hasSleeper(at: openInstant.addingTimeInterval(600)) })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 3 })
        await harness.engine.settled()

        let intermediateEntries = await self.catalogEntries(for: harness.storage)
        let bumpedLiveEntry = try XCTUnwrap(intermediateEntries.first { $0.manifest.segment.hasPrefix("023001_") && $0.manifest.state == .queued })
        XCTAssertEqual(bumpedLiveEntry.manifest.day, "20261025")

        harness.engine.stop()
        await harness.engine.settled()

        let relaunch = self.relaunchEngine(
            for: harness,
            zoneSource: ScriptedWatchCaptureZoneSource(zone: zone)
        )
        relaunch.reconcileOnLaunch()
        await relaunch.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let plantedEntry = try XCTUnwrap(entries.first { $0.manifest.id == plantedManifest.id })
        XCTAssertEqual(plantedEntry.manifest.state, .queued)
        XCTAssertEqual(plantedEntry.manifest.segment, "023000_300")
        XCTAssertEqual(plantedEntry.directoryURL.lastPathComponent, "023000_300")
    }

    func testZoneSnapshotSurvivesTravelAtFinalize() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-09-29T14:55:00.600Z"))
        let tokyoZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let aucklandZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Auckland"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: tokyoZone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        harness.engine.start()
        await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })

        zoneSource.setZone(aucklandZone)
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 2 })
        await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let first = try XCTUnwrap(entries.first { $0.manifest.day == "20260929" && $0.manifest.segment == "235500_300" })
        XCTAssertEqual(first.manifest.state, .queued)
        XCTAssertEqual(first.manifest.tz, "Asia/Tokyo")
        XCTAssertEqual(first.manifest.utcOffsetSeconds, 32400)
        XCTAssertEqual(first.manifest.startedAt, Date(timeIntervalSince1970: floor(openInstant.timeIntervalSince1970)))

        let nextStart = openInstant.addingTimeInterval(300)
        let expectedAucklandDay = harness.storage.paths.dayString(for: nextStart, timeZone: aucklandZone)
        let expectedAucklandProvisional = harness.storage.paths.provisionalSegmentString(for: nextStart, timeZone: aucklandZone)
        let second = try XCTUnwrap(entries.first { $0.manifest.day == expectedAucklandDay && $0.manifest.segment == expectedAucklandProvisional })
        XCTAssertEqual(second.manifest.tz, "Pacific/Auckland")
        XCTAssertEqual(second.manifest.utcOffsetSeconds, aucklandZone.secondsFromGMT(for: nextStart))
    }

    func testZoneSnapshotSurvivesTravelAcrossRelaunch() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-09-29T14:55:00.600Z"))
        let tokyoZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let aucklandZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Auckland"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: tokyoZone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        let day = harness.storage.paths.dayString(for: openInstant, timeZone: tokyoZone)
        let provisional = harness.storage.paths.provisionalSegmentString(for: openInstant, timeZone: tokyoZone)
        let directory = try await harness.storageActor.prepareSegmentDirectory(day: day, segment: provisional)
        let audioURL = harness.storage.audioURL(directory: directory)
        try await harness.storage.fileWriter.writeData(Data("audio-data".utf8), to: audioURL, options: .atomic)
        await harness.audioProbe.setDuration(300, forPath: audioURL.path)

        let persistedManifest = WatchSegmentManifest(
            id: UUID(),
            day: day,
            segment: provisional,
            startedAt: openInstant,
            duration: 0,
            sensors: [.audio],
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .persisted,
            tz: "Asia/Tokyo",
            utcOffsetSeconds: 32400,
            zoneSnapshotRecorded: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(persistedManifest)
        try await harness.storage.fileWriter.writeData(
            manifestData,
            to: harness.storage.manifestURL(directory: directory),
            options: .atomic
        )

        let relaunch = self.relaunchEngine(
            for: harness,
            zoneSource: ScriptedWatchCaptureZoneSource(zone: aucklandZone)
        )
        relaunch.reconcileOnLaunch()
        await relaunch.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first { $0.manifest.day == "20260929" && $0.manifest.segment == "235500_300" })
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertEqual(entry.manifest.tz, "Asia/Tokyo")
        XCTAssertEqual(entry.manifest.utcOffsetSeconds, 32400)
        XCTAssertEqual(entry.manifest.startedAt, Date(timeIntervalSince1970: floor(openInstant.timeIntervalSince1970)))
    }

    func testKolkataOffsetSurvivesFinalizeUnderAuckland() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-09-29T18:25:00.000Z"))
        let kolkataZone = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let aucklandZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Auckland"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: kolkataZone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        harness.engine.start()
        await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })

        zoneSource.setZone(aucklandZone)
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 2 })
        await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first { $0.manifest.startedAt == openInstant })
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertEqual(entry.manifest.day, "20260929")
        XCTAssertEqual(entry.manifest.segment, "235500_300")
        XCTAssertNil(entry.manifest.tz)
        XCTAssertEqual(entry.manifest.utcOffsetSeconds, 19800)
    }

    func testLegacyManifestWithoutZoneKeysFinalizesUnderCurrentZone() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-09-29T14:55:00.000Z"))
        let tokyoZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: tokyoZone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        let day = harness.storage.paths.dayString(for: openInstant, timeZone: tokyoZone)
        let provisional = harness.storage.paths.provisionalSegmentString(for: openInstant, timeZone: tokyoZone)
        let directory = try await harness.storageActor.prepareSegmentDirectory(day: day, segment: provisional)
        let audioURL = harness.storage.audioURL(directory: directory)
        try await harness.storage.fileWriter.writeData(Data("audio-data".utf8), to: audioURL, options: .atomic)
        await harness.audioProbe.setDuration(300, forPath: audioURL.path)

        let legacyManifest = WatchSegmentManifest(
            id: UUID(),
            day: day,
            segment: provisional,
            startedAt: openInstant,
            duration: 0,
            sensors: [.audio],
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: .persisted,
            tz: nil,
            utcOffsetSeconds: nil,
            zoneSnapshotRecorded: false
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(legacyManifest)
        let manifestString = String(decoding: manifestData, as: UTF8.self)
        XCTAssertFalse(manifestString.contains("\"tz\""))
        XCTAssertFalse(manifestString.contains("\"utc_offset_seconds\""))
        try await harness.storage.fileWriter.writeData(
            manifestData,
            to: harness.storage.manifestURL(directory: directory),
            options: .atomic
        )

        let relaunch = self.relaunchEngine(for: harness, zoneSource: zoneSource)
        relaunch.reconcileOnLaunch()
        await relaunch.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first { $0.manifest.id == legacyManifest.id })
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertEqual(entry.manifest.segment, "235500_300")
        XCTAssertEqual(entry.manifest.day, "20260929")
        XCTAssertEqual(entry.manifest.tz, "Asia/Tokyo")
        XCTAssertEqual(entry.manifest.utcOffsetSeconds, 32400)
    }

    func testChainedStemBumpSkipsTwoTakenSeconds() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-10-25T01:30:00.000Z"))
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: zone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        let dir0 = harness.storage.segmentDirectoryURL(day: "20261025", segment: "023000_300")
        try await harness.storage.fileWriter.createDirectory(at: dir0)
        let marker0 = dir0.appendingPathComponent("marker.txt")
        let data0 = Data("marker-0".utf8)
        try await harness.storage.fileWriter.writeData(data0, to: marker0, options: .atomic)

        let dir1 = harness.storage.segmentDirectoryURL(day: "20261025", segment: "023001_300")
        try await harness.storage.fileWriter.createDirectory(at: dir1)
        let marker1 = dir1.appendingPathComponent("marker.txt")
        let data1 = Data("marker-1".utf8)
        try await harness.storage.fileWriter.writeData(data1, to: marker1, options: .atomic)

        harness.engine.start()
        await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 2 })
        await harness.engine.settled()

        let readData0 = try await harness.storage.fileWriter.readData(from: marker0)
        XCTAssertEqual(readData0, data0)
        let readData1 = try await harness.storage.fileWriter.readData(from: marker1)
        XCTAssertEqual(readData1, data1)

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first { $0.manifest.startedAt == openInstant })
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertEqual(entry.manifest.segment, "023002_300")
        XCTAssertEqual(entry.directoryURL.lastPathComponent, "023002_300")
    }

    func testMidnightStemBumpRollsCivilDay() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-09-29T14:59:59.000Z"))
        let tokyoZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: tokyoZone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        let dir = harness.storage.segmentDirectoryURL(day: "20260929", segment: "235959_300")
        try await harness.storage.fileWriter.createDirectory(at: dir)
        let marker = dir.appendingPathComponent("marker.txt")
        let markerData = Data("marker-midnight".utf8)
        try await harness.storage.fileWriter.writeData(markerData, to: marker, options: .atomic)

        harness.engine.start()
        await harness.engine.settled()
        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 2 })
        await harness.engine.settled()

        let readMarker = try await harness.storage.fileWriter.readData(from: marker)
        XCTAssertEqual(readMarker, markerData)

        let entries = await self.catalogEntries(for: harness.storage)
        let entry = try XCTUnwrap(entries.first { $0.manifest.startedAt == openInstant })
        XCTAssertEqual(entry.manifest.state, .queued)
        XCTAssertEqual(entry.manifest.day, "20260930")
        XCTAssertEqual(entry.manifest.segment, "000000_300")
        XCTAssertEqual(entry.directoryURL.lastPathComponent, "000000_300")
        XCTAssertEqual(entry.directoryURL.deletingLastPathComponent().lastPathComponent, "20260930")
        XCTAssertEqual(entry.manifest.startedAt, openInstant)
    }

    func testZoneSourceIsReadOncePerOpenedSegment() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-09-29T14:55:00.000Z"))
        let tokyoZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let zoneSource = ScriptedWatchCaptureZoneSource(zone: tokyoZone)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        harness.engine.start()
        await harness.engine.settled()
        XCTAssertEqual(zoneSource.readCount, 1)

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 2 })
        await harness.engine.settled()
        XCTAssertEqual(zoneSource.readCount, 2)

        let entries = await self.catalogEntries(for: harness.storage)
        XCTAssertEqual(entries.count, 2)
        for entry in entries {
            XCTAssertEqual(entry.manifest.tz, "Asia/Tokyo")
            XCTAssertEqual(entry.manifest.utcOffsetSeconds, tokyoZone.secondsFromGMT(for: entry.manifest.startedAt))
        }
    }

    func testFailedZoneReadDoesNotInventAZone() async throws {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let openInstant = try XCTUnwrap(isoFormatter.date(from: "2026-09-29T14:55:00.000Z"))
        let aucklandZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Auckland"))
        let zoneSource = ScriptedWatchCaptureZoneSource(shouldThrow: true)
        let harness = try self.makeHarness(
            locationAuthorization: .denied,
            now: openInstant,
            zoneSource: zoneSource
        )

        harness.engine.start()
        await harness.engine.settled()
        XCTAssertTrue(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertNil(harness.engine.ownerPresentation.terminalReason)

        let day = harness.storage.paths.dayString(for: openInstant, timeZone: TimeZone(secondsFromGMT: 0)!)
        let segment = harness.storage.paths.provisionalSegmentString(for: openInstant, timeZone: TimeZone(secondsFromGMT: 0)!)
        let manifestURL = harness.storage.paths.manifestURL(
            directory: harness.storage.segmentDirectoryURL(day: day, segment: segment)
        )
        let rawManifestData = try await harness.storage.fileWriter.readData(from: manifestURL)
        let rawManifestString = String(decoding: rawManifestData, as: UTF8.self)
        XCTAssertTrue(rawManifestString.contains("\"tz\":null") || rawManifestString.contains("\"tz\" : null"))
        XCTAssertTrue(rawManifestString.contains("\"utc_offset_seconds\":null") || rawManifestString.contains("\"utc_offset_seconds\" : null"))

        zoneSource.setZone(aucklandZone)
        zoneSource.setShouldThrow(false)

        await self.drain(until: { self.pendingSleeperCount(in: harness.clock) >= 1 })
        harness.clock.advance(by: 300)
        await self.drain(until: { harness.recorder.startURLs.count >= 2 })
        await harness.engine.settled()

        let entries = await self.catalogEntries(for: harness.storage)
        let first = try XCTUnwrap(entries.first { $0.manifest.startedAt == openInstant })
        XCTAssertEqual(first.manifest.state, .queued)
        XCTAssertNil(first.manifest.tz)
        XCTAssertNil(first.manifest.utcOffsetSeconds)
    }

    fileprivate func makeHarness(
        audioPermission: Bool = true,
        microphonePermission: WatchMicrophonePermission? = nil,
        locationAuthorization: WatchLocationAuthorization = .authorized,
        fileWriter: (any WatchFileWriting)? = nil,
        now: Date? = nil,
        zoneSource: (any WatchCaptureZoneSource)? = nil,
        environmentProvider: any WatchRelayDiagnosticsEnvironmentProviding = MockWatchRelayDiagnosticsEnvironmentProvider(),
        signposter: any WatchSignposting = WatchSignpost.live,
        audioSessionNotificationHandoff: @escaping WatchAudioSessionNotificationHandoff = { operation in
            Task { @MainActor in operation() }
        },
        storageSignposter: WatchStorageSignposter = WatchStorageSignposter(),
        monotonicSeconds: @escaping @Sendable () -> Double = WatchCaptureMonotonicClock.seconds
    ) throws -> Harness {
        let recorder = MockWatchAudioRecorder(
            microphonePermission: microphonePermission ?? (audioPermission ? .granted : .denied)
        )
        let audioSession = MockWatchAudioSession()
        let locationProvider = MockWatchLocationProvider(authorizationStatus: locationAuthorization)
        let writer = fileWriter ?? FoundationWatchFileWriter()
        let rootURL = self.tempDirectory
            .appendingPathComponent("Harness-\(UUID().uuidString)", isDirectory: true)
        let storage = try WatchCaptureTestStorage(rootURL: rootURL, fileWriter: writer)
        let clock = MockObserverClock(now: now ?? Date(timeIntervalSince1970: 1_713_624_000))
        let audioProbe = MockWatchAudioProbe()
        let storageActor = WatchCaptureStorageActor(
            paths: storage.paths,
            fileWriter: storage.fileWriter,
            audioProbe: audioProbe,
            storageSignposter: storageSignposter
        )
        let notificationCenter = NotificationCenter()
        let engine = WatchCaptureEngine(
            audioRecorder: recorder,
            audioSession: audioSession,
            locationProvider: locationProvider,
            paths: storage.paths,
            storageActor: storageActor,
            clock: clock,
            zoneSource: zoneSource ?? DeviceWatchCaptureZoneSource(),
            environmentProvider: environmentProvider,
            notificationCenter: notificationCenter,
            signposter: signposter,
            audioSessionNotificationHandoff: audioSessionNotificationHandoff,
            monotonicSeconds: monotonicSeconds
        )
        return Harness(
            engine: engine,
            recorder: recorder,
            audioSession: audioSession,
            locationProvider: locationProvider,
            storage: storage,
            storageActor: storageActor,
            clock: clock,
            audioProbe: audioProbe,
            notificationCenter: notificationCenter
        )
    }

    /// A stopped task may still be parked on the mock clock, which intentionally
    /// does not resume on cancellation. Wait for every released sleep to return
    /// and prove it was cancelled instead of guessing how many yields it needs.
    private func advanceCancelledSleepers(in clock: MockObserverClock) async {
        let pending = clock.pendingSleeperCount
        let completed = clock.completedSleepCancellations.count
        clock.advance(by: WatchCaptureTiming.segmentDurationSeconds)
        await self.drain(until: { clock.completedSleepCancellations.count == completed + pending })
        XCTAssertTrue(clock.completedSleepCancellations.dropFirst(completed).allSatisfy { $0 })
        XCTAssertEqual(clock.pendingSleeperCount, 0)
    }

    /// Yield the cooperative thread until `condition` holds or a bounded cap is hit.
    /// Deterministic replacement for fixed Task.yield() counts after advancing the mock clock.
    /// Yields until `condition` holds, then returns immediately. Fails closed at the
    /// bounded cap: silently returning would let every dependent assertion pass
    /// vacuously. `file`/`line` default to the CALL SITE, so the failure is attributed
    /// to the fixture that waited, not to this helper.
    func drain(
        until condition: () async -> Bool,
        maxYields: Int = 10_000,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        var yields = 0
        while yields < maxYields {
            if await condition() { return }
            await Task.yield()
            yields += 1
        }
        if await condition() { return }
        XCTFail(
            "drain(until:) exhausted \(maxYields) yields without the condition becoming true",
            file: file,
            line: line
        )
    }

    /// Yields until the gate has a parked continuation, then returns immediately.
    /// Fails closed at the bounded cap for the same reason as `drain(until:)`.
    fileprivate func waitForGate(
        _ gate: WatchCaptureHoldGate,
        maxYields: Int = 10_000,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        var yields = 0
        while yields < maxYields {
            if await gate.waiting() { return }
            await Task.yield()
            yields += 1
        }
        if await gate.waiting() { return }
        XCTFail(
            "waitForGate exhausted \(maxYields) yields without the gate suspending",
            file: file,
            line: line
        )
    }

    /// Polls the serializer's exact settled state without creating a losing task
    /// or continuation that a bounded test failure could leave suspended.
    ///
    /// Yields first, then keeps polling on the wall clock until `timeout`: the
    /// serializer's work hops to the storage actor, and on a loaded host those
    /// hops can outlast a yield count alone while the engine is still correct.
    func settleCaptureEngine(
        _ engine: WatchCaptureEngine,
        maxYields: Int = 10_000,
        timeout: Duration = .seconds(30),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        var yields = 0
        while yields < maxYields {
            if engine.lifecycleSerializer.isSettled { return }
            await Task.yield()
            yields += 1
        }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if engine.lifecycleSerializer.isSettled { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        if engine.lifecycleSerializer.isSettled { return }
        XCTFail(
            "settleCaptureEngine exhausted \(maxYields) yields and \(timeout) without settlement",
            file: file,
            line: line
        )
    }

    fileprivate func initialDirectory(in harness: Harness) -> URL {
        let startedAt = harness.clock.now()
        return harness.storage.segmentDirectoryURL(
            day: harness.storage.dayString(for: startedAt),
            segment: harness.storage.provisionalSegmentString(for: startedAt)
        )
    }

    fileprivate func successorDirectory(in harness: Harness) -> URL {
        let startedAt = harness.clock.now().addingTimeInterval(WatchCaptureTiming.segmentDurationSeconds)
        return harness.storage.segmentDirectoryURL(
            day: harness.storage.dayString(for: startedAt),
            segment: harness.storage.provisionalSegmentString(for: startedAt)
        )
    }

    fileprivate func assertTerminalRolloverFailure(in harness: Harness, successorStarts: Int) async throws {
        let recordValue = try await harness.storageActor.readSessionRecord(transactionClass: .captureSafety)
        let record = try XCTUnwrap(recordValue)
        XCTAssertEqual(record.state, .terminal)
        XCTAssertEqual(record.terminalReason, .audioStartFailed)
        XCTAssertEqual(record.terminalDisposition, .detectedStoppedItself)
        XCTAssertNotNil(record.terminalAt)
        XCTAssertFalse(harness.engine.ownerPresentation.isSessionRunning)
        XCTAssertEqual(harness.recorder.startURLs.count, successorStarts)
        XCTAssertFalse(harness.recorder.isRecording)
        XCTAssertEqual(harness.audioSession.setActiveCalls.last, false)
        XCTAssertGreaterThanOrEqual(harness.locationProvider.stopCallCount, 1)
    }

    func pendingSleeperCount(in clock: MockObserverClock) -> Int {
        guard let sleepers = Mirror(reflecting: clock).children.first(where: { $0.label == "sleepers" }) else {
            return 0
        }
        return Mirror(reflecting: sleepers.value).children.count
    }

    func jsonLines(at url: URL) throws -> [[String: Any]] {
        let data = try Data(contentsOf: url)
        return try String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            }
    }

    func readManifestSynchronously(at url: URL) -> WatchSegmentManifest? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WatchSegmentManifest.self, from: Data(contentsOf: url))
    }

    func writeManifest(
        storage: WatchCaptureTestStorage,
        startedAt: Date,
        state: WatchSegmentState,
        sensors: [WatchSensor]
    ) async throws -> URL {
        let day = storage.dayString(for: startedAt)
        let segment = storage.provisionalSegmentString(for: startedAt)
        let storageActor = WatchCaptureStorageActor(
            paths: storage.paths,
            fileWriter: storage.fileWriter
        )
        let directory = try await storageActor.prepareSegmentDirectory(day: day, segment: segment)
        let manifest = WatchSegmentManifest(
            id: UUID(),
            day: day,
            segment: segment,
            startedAt: startedAt,
            duration: 0,
            sensors: sensors,
            partial: false,
            lost: false,
            gap: false,
            fixCount: 0,
            state: state,
            failureReason: nil
        )
        try await storageActor.writeManifest(manifest, ensuringDirectory: false, transactionClass: .captureSafety)
        return directory
    }

    fileprivate func relaunchEngine(
        for harness: Harness,
        zoneSource: (any WatchCaptureZoneSource)? = nil
    ) -> WatchCaptureEngine {
        WatchCaptureEngine(
            audioRecorder: MockWatchAudioRecorder(microphonePermission: .granted),
            audioSession: MockWatchAudioSession(),
            locationProvider: MockWatchLocationProvider(authorizationStatus: .authorized),
            paths: harness.storage.paths,
            storageActor: harness.storageActor,
            clock: harness.clock,
            zoneSource: zoneSource ?? DeviceWatchCaptureZoneSource(),
            environmentProvider: MockWatchRelayDiagnosticsEnvironmentProvider(),
            notificationCenter: NotificationCenter()
        )
    }

    static func fix(
        time: Date = Date(timeIntervalSince1970: 1_713_624_000),
        lat: Double = 39.7392,
        lon: Double = -104.9903,
        alt: Double? = 1609,
        vAcc: Double? = 12,
        speed: Double? = 0,
        course: Double? = 180
    ) -> WatchLocationFix {
        WatchLocationFix(
            t: time,
            lat: lat,
            lon: lon,
            hAcc: 25,
            alt: alt,
            vAcc: vAcc,
            speed: speed,
            course: course,
            stationary: false
        )
    }
}

fileprivate actor WatchCaptureHoldGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isWaitingForResume = false
    private var isOpen = false

    func suspend() async {
        guard !self.isOpen else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.isWaitingForResume = true
        }
        self.isWaitingForResume = false
    }

    func waiting() -> Bool { self.isWaitingForResume }

    func release() {
        self.continuation?.resume()
        self.continuation = nil
    }

    func open() {
        self.isOpen = true
        self.release()
    }
}

@MainActor
fileprivate final class WatchCapturePublicationRecord {
    var statuses: [WatchStatusContext] = []
    var presentations: [WatchCaptureOwnerPresentation] = []
}

@MainActor
fileprivate final class MockWatchAudioSession: WatchAudioSessionControlling {
    var hasSuitableInput = true
    var setActiveCalls: [Bool] = []
    var activeErrors: [any Error] = []
    var setCategoryCalls: [(category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)] = []

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        self.setCategoryCalls.append((category, mode, options))
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        self.setActiveCalls.append(active)
        if active, !self.activeErrors.isEmpty {
            throw self.activeErrors.removeFirst()
        }
    }
}

@MainActor
fileprivate final class ProductionRecorderStore {
    private(set) var handles: [WeakRecorderHandle] = []

    var count: Int { self.handles.count }

    var latest: WeakRecorderHandle? {
        guard let handle = self.handles.last else { return nil }
        handle.forwarder = handle.recorder?.delegate as? WatchAudioRecorderTerminalForwarder
        return handle
    }

    func makeRecorder(url: URL, settings: [String: Any]) throws -> AVAudioRecorder {
        let telemetry = RecorderTelemetry()
        let recorder = try SynchronousFinishAudioRecorder(
            url: url,
            settings: settings,
            telemetry: telemetry
        )
        // The callback double emits no packets. Exercise the empty-file
        // transition and let the path-keyed probe supply the final verdict.
        try Data().write(to: url)
        let handle = WeakRecorderHandle(telemetry: telemetry)
        handle.recorder = recorder
        self.handles.append(handle)
        return recorder
    }
}

/// Counts terminal deliveries that actually reached the sink, so fixtures can
/// converge on proof a callback was delivered instead of a fixed yield count.
@MainActor
fileprivate final class TerminalDeliveryProbe {
    var count = 0
}

fileprivate final class AudioSessionNotificationHandoffProbe: @unchecked Sendable {
    typealias Operation = @MainActor @Sendable () -> Void

    private let operations = OSAllocatedUnfairLock<[Operation]>(initialState: [])

    var pendingCount: Int {
        self.operations.withLock { $0.count }
    }

    func capture(_ operation: @escaping Operation) {
        self.operations.withLock { $0.append(operation) }
    }

    @MainActor
    func releaseAll() {
        let pending = self.operations.withLock { operations -> [Operation] in
            let pending = operations
            operations.removeAll()
            return pending
        }
        for operation in pending {
            operation()
        }
    }
}

@MainActor
fileprivate final class ProductionRolloverSnapshotProbe {
    var value: ProductionRolloverSnapshot?
    var error: (any Error)?
    let publications = WatchCapturePublicationRecord()
}

@MainActor
fileprivate struct ProductionRolloverSnapshot {
    let record: WatchCaptureSessionRecord
    let storageInventory: WatchCaptureStorageInventory
    let presentation: WatchCaptureOwnerPresentation
    let successor: WeakRecorderHandle
    let successorSource: WatchCaptureSourceToken
    let successorTelemetry: RecorderTelemetry.Snapshot
    let predecessorTelemetry: RecorderTelemetry.Snapshot
}

fileprivate struct WatchCaptureStorageInventory: Equatable {
    struct Entry: Equatable {
        let relativePath: String
        let isDirectory: Bool
        let contents: Data?
    }

    let entries: [Entry]
}

@MainActor
fileprivate final class MockWatchAudioRecorder: WatchAudioRecording {
    var url: URL?
    var currentTime: TimeInterval = 0
    var isRecording = false
    var eventSink: (any WatchAudioRecorderEventSink)?
    var startURLs: [URL] = []
    var startSources: [WatchCaptureSourceToken] = []
    var stopCallCount = 0
    var microphonePermission: WatchMicrophonePermission
    var requestPermissionResult: WatchMicrophonePermission = .granted
    var requestPermissionCallCount = 0
    var nextStopDuration: TimeInterval = 300
    var startError: (any Error)?
    var writesBeforeStartError = false
    var stopError: (any Error)?
    var stopErrorOnce: (any Error)?
    var requestPermissionGate: WatchCaptureHoldGate?
    var startObservation: ((URL, WatchCaptureSourceToken) -> Void)?

    init(microphonePermission: WatchMicrophonePermission) {
        self.microphonePermission = microphonePermission
    }

    func requestPermission() async -> WatchMicrophonePermission {
        self.requestPermissionCallCount += 1
        if let requestPermissionGate {
            await requestPermissionGate.suspend()
        }
        self.microphonePermission = self.requestPermissionResult
        return self.requestPermissionResult
    }

    func start(url: URL, source: WatchCaptureSourceToken) throws {
        self.startObservation?(url, source)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let startError, !self.writesBeforeStartError { throw startError }
        try Data("audio".utf8).write(to: url)
        if let startError { throw startError }
        self.url = url
        self.currentTime = 0
        self.isRecording = true
        self.startURLs.append(url)
        self.startSources.append(source)
    }

    func stop() throws -> TimeInterval {
        self.stopCallCount += 1
        if let stopErrorOnce {
            self.stopErrorOnce = nil
            throw stopErrorOnce
        }
        if let stopError { throw stopError }
        self.currentTime = self.nextStopDuration
        self.isRecording = false
        return self.nextStopDuration
    }
}

@MainActor
fileprivate final class MockWatchLocationProvider: WatchLocationProviding {
    var onFix: (@MainActor @Sendable (WatchLocationFix) -> Void)?
    var onAuthorizationChanged: (@MainActor @Sendable (WatchLocationAuthorization) -> Void)?
    var onFailure: (@MainActor @Sendable (any Error) -> Void)?
    private var authorization: WatchLocationAuthorization
    private(set) var authorizationReads = 0
    var authorizationStatus: WatchLocationAuthorization {
        self.authorizationReads += 1
        return self.authorization
    }
    var startCallCount = 0
    var stopCallCount = 0

    init(authorizationStatus: WatchLocationAuthorization) {
        self.authorization = authorizationStatus
    }

    func requestWhenInUseAuthorization() {}

    func start() throws {
        self.startCallCount += 1
    }

    func stop() {
        self.stopCallCount += 1
    }

    func emitFix(_ fix: WatchLocationFix) {
        self.onFix?(fix)
    }

    func emitAuthorization(_ authorization: WatchLocationAuthorization) {
        self.authorization = authorization
        self.onAuthorizationChanged?(authorization)
    }

    func emitFailure(_ error: any Error) {
        self.onFailure?(error)
    }
}

fileprivate actor MockWatchAudioProbe: WatchAudioProbing {
    private var durations: [String: TimeInterval?] = [:]
    private var ioUnknownPaths: Set<String> = []
    // Six re-harnessed legacy tests depend on unseeded URLs reading decodable.
    private var defaultDuration: TimeInterval? = 300

    func setDuration(_ duration: TimeInterval?, forPath path: String) {
        self.durations[path] = .some(duration)
    }

    func markIOUnknown(at path: String) {
        self.ioUnknownPaths.insert(path)
    }

    func clearIOUnknown(at path: String) {
        self.ioUnknownPaths.remove(path)
    }

    func probe(at url: URL) async -> WatchAudioProbeResult {
        if self.ioUnknownPaths.contains(url.path) {
            return .ioUnknown
        }
        if let seeded = self.durations[url.path] {
            if let seeded {
                return seeded > 0 ? .decodable(duration: seeded) : .confirmedUndecodable
            }
            return .confirmedUndecodable
        }
        if let defaultDuration {
            return defaultDuration > 0 ? .decodable(duration: defaultDuration) : .confirmedUndecodable
        }
        return .confirmedUndecodable
    }
}

@MainActor
final class FailingWatchFileWriter: WatchFileWriting {
    nonisolated private let base = FoundationWatchFileWriter()
    nonisolated private let failAppend: Bool
    nonisolated private let failContents: Bool
    var failAtomicReplace: Bool
    var failWriteData: Bool
    var writeDataURLs: [URL] = []
    var appendLineURLs: [URL] = []
    fileprivate var appendLineGate: WatchCaptureHoldGate?
    fileprivate var createDirectoryGateURL: URL?
    fileprivate var createDirectoryGate: WatchCaptureHoldGate?
    fileprivate var writeDataGateURL: URL?
    fileprivate var writeDataGateOrdinal: Int?
    fileprivate var writeDataGate: WatchCaptureHoldGate?
    fileprivate var atomicReplaceGateURL: URL?
    fileprivate var atomicReplaceGate: WatchCaptureHoldGate?
    var readDataURLs: [URL] = []
    var atomicReplaceURLs: [URL] = []
    var removeItemURLs: [URL] = []
    var moveItems: [(source: URL, destination: URL)] = []
    var fingerprintURLs: [URL] = []
    var fileSizeURLs: [URL] = []
    var writeDataObservations: [String: () -> Void] = [:]
    private var atomicReplaceOrdinals: [String: Int] = [:]
    private var writeDataOrdinals: [String: Int] = [:]
    private var appendLineOrdinals: [String: Int] = [:]
    private var atomicReplaceFailures: [String: Set<Int>] = [:]
    private var writeDataFailures: [String: Set<Int>] = [:]
    private var appendLineFailures: [String: Set<Int>] = [:]
    private var fileSizeFailures: Set<String> = []
    private var readFailures: Set<String> = []
    private var createDirectoryFailures: Set<String> = []
    private var contentsCallCount = 0
    private var contentsFailures: Set<Int> = []
    private var removeItemFailures: Set<String> = []

    init(
        failAppend: Bool,
        failContents: Bool = false,
        failAtomicReplace: Bool = false,
        failWriteData: Bool = false
    ) {
        self.failAppend = failAppend
        self.failContents = failContents
        self.failAtomicReplace = failAtomicReplace
        self.failWriteData = failWriteData
    }

    nonisolated func createDirectory(at url: URL) async throws {
        let (gate, shouldFail) = await MainActor.run {
            let gate = self.createDirectoryGateURL == url ? self.createDirectoryGate : nil
            let shouldFail = self.createDirectoryFailures.remove(url.path) != nil
            return (gate, shouldFail)
        }
        if let gate {
            await gate.suspend()
        }
        if shouldFail {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteFileExistsError,
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
        try await self.base.createDirectory(at: url)
    }

    nonisolated func createFileIfNeeded(at url: URL) async throws {
        try await self.base.createFileIfNeeded(at: url)
    }

    nonisolated func fileExists(at url: URL) async -> Bool {
        return await self.base.fileExists(at: url)
    }

    nonisolated func itemKind(at url: URL) async throws -> WatchCaptureStorageItemKind {
        try await self.base.itemKind(at: url)
    }

    nonisolated func fileSize(at url: URL) async throws -> Int64 {
        let shouldFail = await MainActor.run {
            self.fileSizeURLs.append(url)
            return self.fileSizeFailures.contains(url.path)
        }
        if shouldFail {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        return try await self.base.fileSize(at: url)
    }

    nonisolated func fileFingerprint(at url: URL) async throws -> WatchCaptureStorageFileFingerprint? {
        await MainActor.run { self.fingerprintURLs.append(url) }
        return try await self.base.fileFingerprint(at: url)
    }

    nonisolated func readData(from url: URL) async throws -> Data {
        let shouldFail = await MainActor.run {
            self.readDataURLs.append(url)
            return self.readFailures.contains(url.path)
        }
        if shouldFail {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        return try await self.base.readData(from: url)
    }

    private func writeDataOutcome(for url: URL) -> (Bool, WatchCaptureHoldGate?) {
        self.writeDataURLs.append(url)
        let ordinal = self.nextOrdinal(for: url, in: &self.writeDataOrdinals)
        let shouldFail = self.failWriteData || self.writeDataFailures[url.path]?.contains(ordinal) == true
        self.writeDataObservations[url.path]?()
        let gate = self.writeDataGateURL == url
            && (self.writeDataGateOrdinal == nil || self.writeDataGateOrdinal == ordinal)
            ? self.writeDataGate : nil
        return (shouldFail, gate)
    }

    nonisolated func writeData(_ data: Data, to url: URL, options: Data.WritingOptions) async throws {
        let (shouldFail, gate) = await self.writeDataOutcome(for: url)
        if let gate {
            await gate.suspend()
        }
        if shouldFail {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        try await self.base.writeData(data, to: url, options: options)
    }

    private func appendLineOutcome(for url: URL) -> (Bool, WatchCaptureHoldGate?) {
        self.appendLineURLs.append(url)
        let ordinal = self.nextOrdinal(for: url, in: &self.appendLineOrdinals)
        return (
            self.failAppend || self.appendLineFailures[url.path]?.contains(ordinal) == true,
            self.appendLineGate
        )
    }

    nonisolated func appendLine(_ line: Data, to url: URL) async throws {
        let (shouldFail, gate) = await self.appendLineOutcome(for: url)
        if let gate {
            await gate.suspend()
        }
        if shouldFail {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try await self.base.appendLine(line, to: url)
    }

    private func atomicReplaceOutcome(for url: URL) -> (Bool, WatchCaptureHoldGate?) {
        self.atomicReplaceURLs.append(url)
        let ordinal = self.nextOrdinal(for: url, in: &self.atomicReplaceOrdinals)
        return (
            self.failAtomicReplace || self.atomicReplaceFailures[url.path]?.contains(ordinal) == true,
            self.atomicReplaceGateURL == url ? self.atomicReplaceGate : nil
        )
    }

    nonisolated func atomicReplaceFile(at url: URL, with data: Data) async throws {
        let (shouldFail, gate) = await self.atomicReplaceOutcome(for: url)
        if let gate {
            await gate.suspend()
        }
        if shouldFail {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        try await self.base.atomicReplaceFile(at: url, with: data)
    }

    nonisolated func removeItem(at url: URL) async throws {
        let shouldFail = await MainActor.run {
            self.removeItemURLs.append(url)
            return self.removeItemFailures.contains(url.path)
        }
        if shouldFail {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        try await self.base.removeItem(at: url)
    }

    nonisolated func moveItem(at sourceURL: URL, to destinationURL: URL) async throws {
        await MainActor.run { self.moveItems.append((source: sourceURL, destination: destinationURL)) }
        try await self.base.moveItem(at: sourceURL, to: destinationURL)
    }

    nonisolated func contentsOfDirectory(at url: URL) async throws -> [URL] {
        let shouldFail = await MainActor.run {
            self.contentsCallCount += 1
            return self.failContents || self.contentsFailures.contains(self.contentsCallCount)
        }
        if shouldFail {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        return try await self.base.contentsOfDirectory(at: url)
    }

    func failNextAtomicReplace(at url: URL) {
        let next = (self.atomicReplaceOrdinals[url.path] ?? 0) + 1
        self.failAtomicReplace(at: url, ordinal: next)
    }

    func failNextWriteData(at url: URL) {
        let next = (self.writeDataOrdinals[url.path] ?? 0) + 1
        self.failWriteData(at: url, ordinal: next)
    }

    func failNextAppendLine(at url: URL) {
        let next = (self.appendLineOrdinals[url.path] ?? 0) + 1
        self.appendLineFailures[url.path, default: []].insert(next)
    }

    func failAtomicReplace(at url: URL, ordinal: Int) {
        self.atomicReplaceFailures[url.path, default: []].insert(ordinal)
    }

    func failWriteData(at url: URL, ordinal: Int) {
        self.writeDataFailures[url.path, default: []].insert(ordinal)
    }

    func failFileSize(at url: URL) {
        self.fileSizeFailures.insert(url.path)
    }

    func clearFileSizeFailure(at url: URL) {
        self.fileSizeFailures.remove(url.path)
    }

    func failRead(at url: URL) {
        self.readFailures.insert(url.path)
    }

    var currentContentsCallCount: Int { self.contentsCallCount }

    func failContents(atOrdinal ordinal: Int) {
        self.contentsFailures.insert(ordinal)
    }

    func failRemoveItem(at url: URL) {
        self.removeItemFailures.insert(url.path)
    }

    func failCreateDirectory(at url: URL) {
        self.createDirectoryFailures.insert(url.path)
    }

    func clearReadFailure(at url: URL) {
        self.readFailures.remove(url.path)
    }

    private func nextOrdinal(for url: URL, in ordinals: inout [String: Int]) -> Int {
        let ordinal = (ordinals[url.path] ?? 0) + 1
        ordinals[url.path] = ordinal
        return ordinal
    }
}

final class ScriptedWatchCaptureZoneSource: WatchCaptureZoneSource, @unchecked Sendable {
    private struct State {
        var zone: TimeZone
        var shouldThrow: Bool
        var readCount: Int
    }

    private let state: OSAllocatedUnfairLock<State>

    init(zone: TimeZone = TimeZone(identifier: "Asia/Tokyo")!, shouldThrow: Bool = false) {
        self.state = OSAllocatedUnfairLock(initialState: State(zone: zone, shouldThrow: shouldThrow, readCount: 0))
    }

    var currentZone: TimeZone {
        get { self.state.withLock { $0.zone } }
        set { self.state.withLock { $0.zone = newValue } }
    }

    var shouldThrow: Bool {
        get { self.state.withLock { $0.shouldThrow } }
        set { self.state.withLock { $0.shouldThrow = newValue } }
    }

    var readCount: Int {
        self.state.withLock { $0.readCount }
    }

    func setZone(_ zone: TimeZone) {
        self.state.withLock { $0.zone = zone }
    }

    func setShouldThrow(_ shouldThrow: Bool) {
        self.state.withLock { $0.shouldThrow = shouldThrow }
    }

    func currentTimeZone() throws -> TimeZone {
        try self.state.withLock { state in
            state.readCount += 1
            if state.shouldThrow {
                throw NSError(domain: "WatchCaptureTests.ScriptedWatchCaptureZoneSource", code: 1, userInfo: nil)
            }
            return state.zone
        }
    }
}

/// Counts storage-actor transactions as they begin.
fileprivate final class StorageTransactionCounter: WatchStorageSignpostIntervalSink, @unchecked Sendable {
    let isEnabled = true
    private let lock = NSLock()
    private var began = 0

    var count: Int {
        self.lock.withLock { self.began }
    }

    func begin(_ boundary: WatchSignpostBoundary, fields: WatchSignpostFields) -> WatchStorageSignpostInvocation {
        if boundary == .storageActorTransactionElapsed {
            self.lock.withLock { self.began += 1 }
        }
        return WatchStorageSignpostInvocation(boundary: boundary, state: nil)
    }

    func end(_ invocation: WatchStorageSignpostInvocation, fields: WatchSignpostFields) {}
}

/// A monotonic clock that moves one millisecond each time it is read.
fileprivate final class MonotonicTicks: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 100.0

    var next: @Sendable () -> Double {
        { [self] in
            self.lock.withLock {
                self.seconds += 0.001
                return self.seconds
            }
        }
    }
}
