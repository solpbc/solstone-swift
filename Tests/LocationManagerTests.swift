// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import CoreLocation
import Foundation
import Observation
import os
import XCTest

nonisolated final class LocationManagerTests: XCTestCase {
    @MainActor private lazy var provider = MockLocationProvider()
    @MainActor private lazy var clock = MockObserverClock()
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    @MainActor private lazy var mobileSegmentUploader = MobileSegmentUploader(
        store: MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true)),
        clock: self.clock
    )
    @MainActor private lazy var mobileSegmentEngine = MobileSegmentEngine(
        uploader: self.mobileSegmentUploader,
        clock: self.clock
    )

    override func setUp() {
        super.setUp()
        self.suiteName = "LocationManagerTests.\(UUID().uuidString)"
        self.defaults = UserDefaults(suiteName: self.suiteName)
        self.defaults.removePersistentDomain(forName: self.suiteName)
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocationManagerTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        self.defaults.removePersistentDomain(forName: self.suiteName)
        self.defaults = nil
        self.suiteName = nil
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        super.tearDown()
    }

    @MainActor
    func testInitDoesNotRequestAuthorizationBeforeTierChoice() async {
        _ = self.makeManager()

        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
    }

    @MainActor
    func testSharingGrantReturnsInitialRawProviderCapabilityBeforeActive() async {
        self.provider.capability = .always(accuracy: .reduced)
        let manager = self.makeManager()

        XCTAssertEqual(manager.sharingGrant, .always(accuracy: .reduced))
        XCTAssertEqual(manager.sourceState, .readyToSetUp)
    }

    @MainActor
    func testSharingGrantTracksAuthorizationChangesWhileActive() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        XCTAssertEqual(manager.sharingGrant, .always(accuracy: .full))

        self.provider.emitAuthorization(.always(accuracy: .reduced))
        await self.yieldToMainActor()

        XCTAssertEqual(manager.sharingGrant, .always(accuracy: .reduced))
        XCTAssertEqual(manager.sourceState, .active)

        self.provider.emitAuthorization(.whenInUse(accuracy: .reduced))
        await self.yieldToMainActor()

        XCTAssertEqual(manager.sharingGrant, .whenInUse(accuracy: .reduced))
        XCTAssertEqual(manager.sourceState, .needsAttention)
    }

    @MainActor
    func testIsSustainingBackgroundFalseWhenAlwaysTierOnlyHasWhenInUse() async {
        self.provider.capability = .whenInUse(accuracy: .reduced)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        self.provider.emitAuthorization(.whenInUse(accuracy: .reduced))
        await self.yieldToMainActor()

        XCTAssertFalse(manager.isSustainingBackground)
        guard case .error = manager.state else {
            return XCTFail("Expected non-active state")
        }
    }

    @MainActor
    func testIsSustainingBackgroundOnlyTrueForActiveFullTierWithFullAlways() async {
        // .light never sustains background regardless of authorization.
        self.provider.capability = .whenInUse(accuracy: .full)
        let lightManager = self.makeManager()
        await lightManager.start(tier: .light)
        await self.yieldToMainActor()
        XCTAssertFalse(lightManager.isSustainingBackground)
        await lightManager.stop()

        self.provider.capability = .always(accuracy: .full)
        let lightAlwaysManager = self.makeManager()
        await lightAlwaysManager.start(tier: .light)
        await self.yieldToMainActor()
        XCTAssertFalse(lightAlwaysManager.isSustainingBackground)
        await lightAlwaysManager.stop()

        // .balanced never sustains background even with Always + full accuracy,
        // while keeping beginBackgroundSustain and [.visits, .significantChanges] active.
        self.provider.beginBackgroundSustainCallCount = 0
        self.provider.capability = .always(accuracy: .reduced)
        let balancedReduced = self.makeManager()
        await balancedReduced.start(tier: .balanced)
        await self.yieldToMainActor()
        XCTAssertFalse(balancedReduced.isSustainingBackground)
        XCTAssertEqual(self.provider.beginBackgroundSustainCallCount, 1)
        XCTAssertEqual(self.provider.currentStartedModes, [.visits, .significantChanges])
        await balancedReduced.stop()

        self.provider.beginBackgroundSustainCallCount = 0
        self.provider.capability = .always(accuracy: .full)
        let balancedFull = self.makeManager()
        await balancedFull.start(tier: .balanced)
        await self.yieldToMainActor()
        XCTAssertFalse(balancedFull.isSustainingBackground)
        XCTAssertEqual(self.provider.beginBackgroundSustainCallCount, 1)
        XCTAssertEqual(self.provider.currentStartedModes, [.visits, .significantChanges])
        await balancedFull.stop()

        // .full sustains only when active with .always(accuracy: .full).
        self.provider.capability = .always(accuracy: .full)
        let fullManager = self.makeManager()
        await fullManager.start(tier: .full)
        await self.yieldToMainActor()
        XCTAssertTrue(fullManager.isSustainingBackground)

        // Switching down to .balanced flips isSustainingBackground to false.
        await fullManager.changeTier(.balanced)
        await self.yieldToMainActor()
        XCTAssertFalse(fullManager.isSustainingBackground)

        // Switching back to .full restores sustain; dropping accuracy to .reduced turns it off.
        await fullManager.changeTier(.full)
        await self.yieldToMainActor()
        XCTAssertTrue(fullManager.isSustainingBackground)

        self.provider.emitAuthorization(.always(accuracy: .reduced))
        await self.yieldToMainActor()
        XCTAssertFalse(fullManager.isSustainingBackground)

        // Restoring full accuracy turns it back on; stop() clears it.
        self.provider.emitAuthorization(.always(accuracy: .full))
        await self.yieldToMainActor()
        XCTAssertTrue(fullManager.isSustainingBackground)

        await fullManager.stop()
        XCTAssertFalse(fullManager.isSustainingBackground)
    }

    @MainActor
    func testSunArcPresentationCoordinateTracksOnlyActiveFixesAndClearsAtLifecycleBoundaries() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        let fix = MockLocationProvider.fix()
        let coordinate = SunArcCoordinate(latitude: fix.lat, longitude: fix.lon)

        self.provider.emitFix(fix)
        await self.yieldToMainActor()
        XCTAssertNil(manager.sunArcPresentationCoordinate)

        await manager.start(tier: .balanced)
        self.provider.emitFix(fix)
        await self.yieldToMainActor()
        XCTAssertEqual(manager.sunArcPresentationCoordinate, coordinate)

        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()
        XCTAssertNil(manager.sunArcPresentationCoordinate)

        self.provider.emitFix(fix)
        await self.yieldToMainActor()
        XCTAssertEqual(manager.sunArcPresentationCoordinate, coordinate)

        await manager.stop()
        XCTAssertNil(manager.sunArcPresentationCoordinate)
    }

    @MainActor
    func testSunArcPresentationCoordinateSuppressesSubThresholdJitterWhileRecordingAllFixes() async throws {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        func trackCoordinateInvalidations(during action: () async -> Void) async -> Int {
            let invalidations = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking {
                _ = manager.sunArcPresentationCoordinate
            } onChange: {
                invalidations.withLock { $0 += 1 }
            }
            await action()
            return invalidations.withLock { $0 }
        }

        func makeFix(lat: Double, lon: Double, offsetSeconds: TimeInterval) -> LocationFix {
            LocationFix(
                t: Date(timeIntervalSince1970: 1_713_624_000 + offsetSeconds),
                lat: lat,
                lon: lon,
                hAcc: 25,
                alt: nil,
                vAcc: nil,
                speed: nil,
                course: nil,
                stationary: false
            )
        }

        let denver = SunArcCoordinate(latitude: 39.7392, longitude: -104.9903)
        let initialFix = makeFix(lat: denver.latitude, lon: denver.longitude, offsetSeconds: 0)
        let initialInvalidations = await trackCoordinateInvalidations {
            self.provider.emitFix(initialFix)
            await self.yieldToMainActor()
        }
        XCTAssertEqual(initialInvalidations, 1)
        XCTAssertEqual(manager.sunArcPresentationCoordinate, denver)

        // Sub-threshold GPS jitter must not invalidate `@Observable` consumers while raw fixes keep recording.
        let jitterFixes = [
            makeFix(lat: 39.7401, lon: -104.9890, offsetSeconds: 10),
            makeFix(lat: 39.7450, lon: -104.9950, offsetSeconds: 20),
            makeFix(lat: 39.7392, lon: -104.9903, offsetSeconds: 30),
        ]
        for fix in jitterFixes {
            let count = await trackCoordinateInvalidations {
                self.provider.emitFix(fix)
                await self.yieldToMainActor()
            }
            XCTAssertEqual(count, 0, "sub-threshold jitter must not invalidate sunArcPresentationCoordinate")
            XCTAssertEqual(manager.sunArcPresentationCoordinate, denver)
        }

        // Crossing the coarse threshold (>= 0.1 deg) publishes one update.
        let moved = SunArcCoordinate(latitude: 39.8500, longitude: -104.9903)
        let movedFix = makeFix(lat: moved.latitude, lon: moved.longitude, offsetSeconds: 40)
        let movedInvalidations = await trackCoordinateInvalidations {
            self.provider.emitFix(movedFix)
            await self.yieldToMainActor()
        }
        XCTAssertEqual(movedInvalidations, 1)
        XCTAssertEqual(manager.sunArcPresentationCoordinate, moved)

        // Stopping clears the presentation coordinate once and flushes all 5 raw fixes to disk.
        let stopInvalidations = await trackCoordinateInvalidations {
            await manager.stop()
        }
        XCTAssertEqual(stopInvalidations, 1)
        XCTAssertNil(manager.sunArcPresentationCoordinate)

        // Clearing when already nil produces 0 invalidations.
        let redundantStopInvalidations = await trackCoordinateInvalidations {
            await manager.stop()
        }
        XCTAssertEqual(redundantStopInvalidations, 0)

        let payload = try self.pendingLocationPayload()
        let fixLines = payload.split(separator: "\n").filter { $0.contains("solstone.location.fix") }
        XCTAssertEqual(fixLines.count, 5, "all raw fixes including sub-threshold jitter must be recorded")
        let recordedLats: [Double] = try fixLines.map { line in
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            )
            return try XCTUnwrap(object["lat"] as? Double)
        }
        let expectedLats = [39.7392, 39.7401, 39.7450, 39.7392, 39.8500]
        XCTAssertEqual(recordedLats.count, expectedLats.count)
        for (recorded, expected) in zip(recordedLats, expectedLats) {
            XCTAssertEqual(recorded, expected, accuracy: 1e-6)
        }
    }

    @MainActor
    func testSunArcPresentationCoordinateClearsWhenActiveTierChangeBecomesUnsatisfied() async {
        self.provider.capability = .always(accuracy: .reduced)
        let manager = self.makeManager()
        let fix = MockLocationProvider.fix()
        let coordinate = SunArcCoordinate(latitude: fix.lat, longitude: fix.lon)

        await manager.start(tier: .balanced)
        self.provider.emitFix(fix)
        await self.yieldToMainActor()
        XCTAssertEqual(manager.sunArcPresentationCoordinate, coordinate)

        await manager.changeTier(.full)

        XCTAssertNil(manager.sunArcPresentationCoordinate)
        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }
    }

    @MainActor
    func testSunArcPresentationCoordinateClearsOnSatisfiedTierChangeRestart() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        let fix = MockLocationProvider.fix()
        let coordinate = SunArcCoordinate(latitude: fix.lat, longitude: fix.lon)

        await manager.start(tier: .balanced)
        self.provider.emitFix(fix)
        await self.yieldToMainActor()
        XCTAssertEqual(manager.sunArcPresentationCoordinate, coordinate)

        // `.full` is satisfied by `.always(accuracy: .full)`, so this restarts the
        // provider for the new tier rather than marking a gap — the stale fix from
        // the old tier must not survive the restart.
        await manager.changeTier(.full)

        XCTAssertNil(manager.sunArcPresentationCoordinate)
        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }
    }

    @MainActor
    func testIsSustainingBackgroundFalseWhenAlwaysRevokedWhileActive() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .full)
        await self.yieldToMainActor()
        XCTAssertTrue(manager.isSustainingBackground)

        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()

        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }
        XCTAssertFalse(manager.isSustainingBackground)
        XCTAssertEqual(self.provider.endBackgroundSustainCallCount, 1)
    }

    @MainActor
    func testLightRequestsWhenInUseOnlyAndStartsVisits() async {
        let manager = self.makeManager()

        await manager.start(tier: .light)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 1)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(manager.sourceState, .enrolling)

        self.provider.emitAuthorization(.whenInUse(accuracy: .reduced))
        await self.yieldToMainActor()

        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 1)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.currentStartedModes, [.visits])
        XCTAssertEqual(manager.sourceState, .active)
    }

    @MainActor
    func testBalancedRequestsAlwaysFromAuthorizationCallback() async {
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 1)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)

        self.provider.emitAuthorization(.whenInUse(accuracy: .reduced))
        await self.yieldToMainActor()
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 1)
        XCTAssertEqual(manager.sourceState, .enrolling)

        self.provider.emitAuthorization(.always(accuracy: .reduced))
        await self.yieldToMainActor()
        XCTAssertEqual(self.provider.currentStartedModes, [.visits, .significantChanges])
        XCTAssertEqual(manager.sourceState, .active)
    }

    @MainActor
    func testAlwaysTierDeclineResolvesAfterBoundedWait() async {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 1)
        await self.waitForPendingSleeperCount(1)

        self.clock.advance(by: 11)
        await self.yieldToMainActor()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(manager.recoveryActions, [.openSettings, .matchToAllowed(suggestedTier: .light)])
    }

    @MainActor
    func testAlwaysTierGrantBeforeBoundedWaitKeepsActive() async {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        await self.waitForPendingSleeperCount(1)

        self.provider.emitAuthorization(.always(accuracy: .reduced))
        await self.yieldToMainActor()
        let startCallCount = self.provider.startCallCount
        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }

        self.clock.advance(by: 11)
        await self.yieldToMainActor()

        guard case .active = manager.state else {
            return XCTFail("Expected active state after bounded wait")
        }
        XCTAssertEqual(self.provider.startCallCount, startCallCount)
    }

    @MainActor
    func testAlwaysTierBoundedWaitCancelledOnStop() async {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        await self.waitForPendingSleeperCount(1)

        await manager.stop()
        XCTAssertEqual(manager.state, .idle)

        self.clock.advance(by: 11)
        await self.yieldToMainActor()

        XCTAssertEqual(manager.state, .idle)
        XCTAssertEqual(self.clock.pendingSleeperCount, 0)
    }

    @MainActor
    func testResumeIfEnabledRepollsStartingAndActivatesWithAlwaysGrant() async {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        await self.waitForPendingSleeperCount(1)

        self.provider.capability = .always(accuracy: .reduced)
        await manager.resumeIfEnabled()
        let startCallCount = self.provider.startCallCount
        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }

        self.clock.advance(by: 11)
        await self.yieldToMainActor()

        guard case .active = manager.state else {
            return XCTFail("Expected active state after bounded wait")
        }
        XCTAssertEqual(self.provider.startCallCount, startCallCount)
    }

    @MainActor
    func testResumeIfEnabledRepollsStartingAndErrorsWhenStillWhenInUse() async {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        await self.waitForPendingSleeperCount(1)

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        self.clock.advance(by: 11)
        await self.yieldToMainActor()
        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
    }

    @MainActor
    func testFullRequiresAlwaysFullAccuracy() async {
        let manager = self.makeManager()

        await manager.start(tier: .full)
        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 1)

        self.provider.emitAuthorization(.always(accuracy: .reduced))
        await self.yieldToMainActor()
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertNil(self.provider.currentStartedModes)

        self.provider.emitAuthorization(.always(accuracy: .full))
        await self.yieldToMainActor()
        XCTAssertEqual(self.provider.currentStartedModes, [.liveUpdates, .significantChanges])
        XCTAssertEqual(manager.sourceState, .active)
    }

    @MainActor
    func testLesserGrantKeepsTierAndStartedModesUnchanged() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        XCTAssertEqual(self.provider.currentStartedModes, [.visits, .significantChanges])

        let startCallCount = self.provider.startCallCount
        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()

        XCTAssertEqual(manager.tier, .balanced)
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(self.provider.startCallCount, startCallCount)
        XCTAssertEqual(self.provider.currentStartedModes, [.visits, .significantChanges])
    }

    @MainActor
    func testSufficientAuthorizationCallbackDoesNotRestartObservation() async {
        self.provider.capability = .always(accuracy: .reduced)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        XCTAssertEqual(self.provider.currentStartedModes, [.visits, .significantChanges])

        let startCallCount = self.provider.startCallCount
        self.provider.emitAuthorization(.always(accuracy: .full))
        await self.yieldToMainActor()

        XCTAssertEqual(manager.tier, .balanced)
        XCTAssertEqual(manager.sourceState, .active)
        XCTAssertEqual(self.provider.startCallCount, startCallCount)
        XCTAssertEqual(self.provider.currentStartedModes, [.visits, .significantChanges])
    }

    @MainActor
    func testRestrictedExposesNoOpenSettingsRecovery() async {
        self.provider.capability = .restricted
        let manager = self.makeManager()

        await manager.start(tier: .balanced)

        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttention, SourceAttention(message: LocationVocabulary.restrictedBody))
        XCTAssertEqual(manager.recoveryActions, [])
    }

    @MainActor
    func testDeniedExposesOpenSettingsRecovery() async {
        self.provider.capability = .denied
        let manager = self.makeManager()

        await manager.start(tier: .balanced)

        // ⚠ The subject of this test is the RECOVERY, and it survives the state word: an
        // owner who declined still gets the ios-settings route, which ios itself will not
        // re-offer. The word is `ready to set up` because they declined rather than broke
        // something — covered directly by the two declined-permission tests above.
        XCTAssertEqual(manager.sourceState, .readyToSetUp)
        XCTAssertEqual(manager.recoveryActions, [.openSettings])
    }

    @MainActor
    func testSegmentationCreatesMobileSegmentBundleEvery300Seconds() async throws {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        self.provider.emitFix(MockLocationProvider.fix())
        self.clock.advance(by: 300)
        await self.yieldToMainActor()

        let summary = self.mobileSegmentUploader.summary(for: .location)
        XCTAssertEqual(summary.pendingCount, 1)
        let manifest = try self.pendingLocationManifest()
        XCTAssertEqual(manifest.location.fixCount, 1)
        XCTAssertEqual(manifest.location.durationS, 300)
    }

    @MainActor
    func testEmptySegmentSkippedOnTimer() async throws {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        self.clock.advance(by: 300)
        await self.yieldToMainActor()

        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, 0)
        XCTAssertEqual(try self.emptyTombstoneCount(), 1)
        guard case .active(let session) = manager.state else {
            return XCTFail("Expected active state")
        }
        XCTAssertEqual(session.currentSegmentIndex, 0)
    }

    @MainActor
    func testGapOnlySegmentCreatesHeaderOnlyMobileSegmentBundle() async throws {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .light)
        await self.yieldToMainActor()

        self.provider.emitGap()
        await self.yieldToMainActor()
        self.clock.advance(by: 300)
        await self.yieldToMainActor()

        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, 1)
        XCTAssertEqual(try self.emptyTombstoneCount(), 0)
        let manifest = try self.pendingLocationManifest()
        XCTAssertEqual(manifest.location.state, .finalizedArtifact)
        XCTAssertEqual(manifest.location.fixCount, 0)
        try self.assertHeaderOnlyGapPayload()
    }

    @MainActor
    func testSegmentWithFixCreatesMobileSegmentBundle() async throws {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .light)
        await self.yieldToMainActor()

        let fix = MockLocationProvider.fix()
        self.provider.emitFix(fix)
        await self.yieldToMainActor()
        self.clock.advance(by: 300)
        await self.yieldToMainActor()

        let summary = self.mobileSegmentUploader.summary(for: .location)
        XCTAssertEqual(summary.pendingCount, 1)
        let payload = try self.pendingLocationPayload()
        XCTAssertTrue(payload.contains(#""lat""#))
        XCTAssertTrue(payload.contains(#""lon""#))
    }

    @MainActor
    func testCoveredSecondsNotInflatedAfterSkippedEmptyWindow() async throws {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .light)
        await self.yieldToMainActor()

        self.clock.advance(by: 300)
        await self.yieldToMainActor()
        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, 0)
        XCTAssertEqual(try self.emptyTombstoneCount(), 1)

        self.provider.emitFix(MockLocationProvider.fix())
        await self.yieldToMainActor()
        self.clock.advance(by: 300)
        await self.yieldToMainActor()

        let manifest = try self.pendingLocationManifest()
        XCTAssertEqual(manifest.location.durationS, 300)
    }

    @MainActor
    func testStopFlushesFinalPartialSegment() async throws {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .light)

        self.provider.emitVisit(MockLocationProvider.visit())
        await self.yieldToMainActor()
        await manager.stop()

        let summary = self.mobileSegmentUploader.summary(for: .location)
        XCTAssertEqual(summary.pendingCount, 1)
        XCTAssertTrue(try self.pendingLocationPayload().contains("solstone.location.visit"))
    }

    @MainActor
    func testProviderGapSetsBatchGapAndResetsAfterEnqueue() async throws {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .light)
        await self.waitForPendingSleeperCount(2)

        self.provider.emitGap()
        await self.yieldToMainActor()
        // A location segment arms two timers: rotation and liveness. An advance only
        // fires timers already armed, and the engine re-arms rotation only after it
        // finishes closing the window, so wait for both before each advance and
        // before asserting. A fixed sleep lost this race on a loaded host.
        self.clock.advance(by: 300)
        await self.waitForPendingSleeperCount(2)
        self.clock.advance(by: 300)
        await self.waitForPendingSleeperCount(2)

        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, 1)
        XCTAssertEqual(try self.emptyTombstoneCount(), 1)
        let manifest = try self.pendingLocationManifest()
        XCTAssertEqual(manifest.location.state, .finalizedArtifact)
        XCTAssertEqual(manifest.location.fixCount, 0)
        try self.assertHeaderOnlyGapPayload()
    }

    @MainActor
    func testStationaryAlwaysStaysActiveWithoutGap() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        self.clock.advance(by: 3600)
        await self.yieldToMainActor()

        XCTAssertTrue(manager.isAuthorizationSufficient(for: .balanced))
        XCTAssertEqual(manager.sourceState, .active)
        XCTAssertNil(manager.sourceAttention)
        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, 0)
    }

    @MainActor
    func testTierChangePersistsRestartsModesAndDoesNotEnqueue() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        let pendingBefore = self.mobileSegmentUploader.summary(for: .location).pendingCount

        await manager.changeTier(.full)

        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, pendingBefore)
        XCTAssertEqual(manager.tier, .full)
        XCTAssertEqual(self.defaults.string(forKey: "location.tier"), "full")
        XCTAssertEqual(self.provider.currentStartedModes, [.liveUpdates, .significantChanges])
    }

    @MainActor
    func testTierPersistsAcrossReinitWithSameSuite() async {
        var manager: LocationManager? = self.makeManager()
        await manager?.changeTier(.full)
        manager = nil

        let nextProvider = MockLocationProvider()
        let nextManager = LocationManager(
            provider: nextProvider,
            mobileSegmentEngine: self.mobileSegmentEngine,
            clock: self.clock,
            defaults: self.defaults
        )

        XCTAssertEqual(nextManager.tier, .full)
    }

    @MainActor
    func testEnabledPausedPersistenceWritePoints() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        XCTAssertEqual(self.defaults.bool(forKey: "location.enabled"), true)
        XCTAssertEqual(self.defaults.bool(forKey: "location.paused"), false)

        await manager.pause()
        XCTAssertEqual(self.defaults.bool(forKey: "location.enabled"), true)
        XCTAssertEqual(self.defaults.bool(forKey: "location.paused"), true)
        XCTAssertEqual(manager.sourceState, .paused)

        await manager.resume()
        XCTAssertEqual(self.defaults.bool(forKey: "location.enabled"), true)
        XCTAssertEqual(self.defaults.bool(forKey: "location.paused"), false)
        XCTAssertEqual(manager.sourceState, .active)
    }

    @MainActor
    func testChangeTierDoesNotTouchEnabledPausedPersistence() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        self.defaults.set(false, forKey: "location.enabled")
        self.defaults.set(true, forKey: "location.paused")

        await manager.changeTier(.full)

        XCTAssertEqual(self.defaults.bool(forKey: "location.enabled"), false)
        XCTAssertEqual(self.defaults.bool(forKey: "location.paused"), true)
    }

    @MainActor
    func testIncompleteOnStopsInheritedMonitoringAndWaitsForAChoice() async throws {
        for (key, values) in [
            ("location.paused", [nil, 0, 1, "false", "yes", [true]] as [Any?]),
            ("location.tier", [nil, "unknown", true, 1, ["light"]] as [Any?])
        ] {
            for value in values {
                self.saveLocation()
                self.seedDamagedValue(value, forKey: key)
                let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
                try await provider.startObservation(modes: [.visits, .significantChanges])
                await provider.beginBackgroundSustain()
                let manager = LocationManager(
                    provider: provider, mobileSegmentEngine: self.mobileSegmentEngine,
                    clock: self.clock, defaults: self.defaults
                )
                XCTAssertEqual(manager.sourceState, .needsAttention)
                XCTAssertNotNil(manager.sourceAttention)
                XCTAssertFalse(locationShowsEnrollment(state: manager.sourceState, hasAttention: manager.sourceAttention != nil))
                await manager.resumeIfEnabled()
                XCTAssertFalse(provider.isObserving)
                XCTAssertFalse(provider.isSustaining)
                XCTAssertTrue(provider.modes.isEmpty)
                XCTAssertFalse(self.mobileSegmentEngine.currentSources.contains(.location))
                await manager.start(tier: .defaultTier)
                await manager.resume()
                await manager.matchToAllowed()
                await manager.changeTier(.light)
                await LocationEnrollmentCoordinator(manager: manager).confirm()
                provider.onAuthorizationChanged?(provider.capability)
                await self.yieldToMainActor()
                await manager.resumeIfEnabled()
                XCTAssertEqual(provider.startCallCount, 1, "only the inherited observation")
                XCTAssertEqual(manager.sourceState, .needsAttention)
                await manager.stop()
            }
        }
    }

    @MainActor
    func testOnlyBooleanOnRearmsLocation() async {
        self.provider.capability = .always(accuracy: .full)
        for value in [nil, false, 1, "YES", "true", [true]] as [Any?] {
            self.saveLocation()
            self.seedDamagedValue(value, forKey: "location.enabled")
            let manager = self.makeManager()
            await manager.resumeIfEnabled()
            XCTAssertEqual(manager.sourceState, .readyToSetUp)
            XCTAssertFalse(manager.isEnabled)
            await manager.stop()
        }
        XCTAssertEqual(self.provider.startCallCount, 0)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
    }

    @MainActor
    func testExplicitChoicesReplaceEqualNumericValuesWithBooleans() async {
        self.provider.capability = .always(accuracy: .full)
        self.saveLocation(tier: "light")
        self.seedDamagedValue(0, forKey: "location.paused")
        let resume = self.makeManager()
        await resume.confirmRecovery(tier: .light)
        XCTAssertEqual(resume.sourceState, .active)
        await resume.stop()
        let next = self.makeManager()
        await next.resumeIfEnabled()
        XCTAssertEqual(next.sourceState, .active)
        await next.stop()

        self.seedDamagedValue(1, forKey: "location.paused")
        let pause = self.makeManager()
        await pause.pause()
        let paused = self.makeManager()
        await paused.resumeIfEnabled()
        XCTAssertNil(paused.incompleteChoice)
        XCTAssertEqual(paused.sourceState, .paused)

        self.seedDamagedValue(1, forKey: "location.enabled")
        let setup = self.makeManager()
        XCTAssertFalse(setup.isEnabled)
        await setup.start(tier: .light)
        XCTAssertTrue(setup.isEnabled)
        await setup.stop()
        let final = self.makeManager()
        await final.resumeIfEnabled()
        XCTAssertEqual(final.sourceState, .active)
        await final.stop()
    }

    @MainActor
    func testLosingTheLevelWhileActiveEndsLocation() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .full)
        self.provider.emitFix()
        await self.waitUntil { manager.sunArcPresentationCoordinate != nil }
        self.clock.advance(by: 10)
        self.defaults.removeObject(forKey: "location.tier")
        await manager.resumeIfEnabled()
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertNil(manager.sunArcPresentationCoordinate)
        XCTAssertFalse(self.mobileSegmentEngine.currentSources.contains(.location))
        XCTAssertEqual(self.provider.stopCallCount, 1)
        XCTAssertEqual(self.provider.endBackgroundSustainCallCount, 1)
        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, 1)
    }

    @MainActor
    func testSavedModesAndExplicitRecoverySurviveRelaunch() async throws {
        let modes: [String: Set<LocationObservationMode>] = [
            "light": [.visits],
            "balanced": [.visits, .significantChanges],
            "full": [.liveUpdates, .significantChanges]
        ]
        for (level, expected) in modes {
            self.saveLocation(tier: level)
            let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
            let manager = LocationManager(
                provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
            )
            await manager.resumeIfEnabled()
            XCTAssertEqual(provider.modes, expected)
            await manager.stop()

            self.defaults.removeObject(forKey: "location.paused")
            try await provider.startObservation(modes: [.visits, .significantChanges])
            let next = LocationManager(
                provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
            )
            let choice = try XCTUnwrap(next.incompleteChoice)
            XCTAssertEqual(choice.tier?.rawValue, level)
            XCTAssertNil(choice.paused)
            await next.confirmRecovery(tier: try XCTUnwrap(choice.tier))
            XCTAssertEqual(provider.modes, expected)
            XCTAssertEqual(next.sourceState, .active)
            await next.stop()

            self.provider.capability = .always(accuracy: .full)
            let relaunched = self.makeManager()
            await relaunched.resumeIfEnabled()
            XCTAssertEqual(self.provider.currentStartedModes, expected)
            await relaunched.stop()
        }
    }

    @MainActor
    func testPausedWithNoLevelNeedsSelectionEvenAfterPermissionChange() async {
        self.saveLocation(paused: true)
        self.defaults.removeObject(forKey: "location.tier")
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.resumeIfEnabled()
        await manager.resume()
        await manager.matchToAllowed()
        let coordinator = LocationEnrollmentCoordinator(manager: manager)
        await coordinator.confirm()
        self.provider.emitAuthorization(.always(accuracy: .full))
        await self.yieldToMainActor()
        XCTAssertEqual(manager.sourceState, .paused)
        XCTAssertNotNil(manager.incompleteChoice)
        XCTAssertNil(manager.incompleteChoice?.tier)
        XCTAssertTrue(self.defaults.bool(forKey: "location.paused"))
        XCTAssertNil(self.defaults.object(forKey: "location.tier"))
        XCTAssertEqual(self.provider.startCallCount, 0)
        XCTAssertEqual(self.provider.beginBackgroundSustainCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)

        let next = self.makeManager()
        await next.resumeIfEnabled()
        XCTAssertEqual(next.sourceState, .paused)
        self.provider.capability = .whenInUse(accuracy: .full)
        await next.confirmRecovery(tier: .full)
        XCTAssertNil(next.incompleteChoice)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 1)
        XCTAssertEqual(self.provider.startCallCount, 0)
        self.provider.emitAuthorization(.always(accuracy: .full))
        await self.waitUntil { next.sourceState == .active }
        XCTAssertEqual(self.provider.startCallCount, 1)
        XCTAssertEqual(self.provider.currentStartedModes, [.liveUpdates, .significantChanges])
        await next.stop()
        let final = self.makeManager()
        await final.resumeIfEnabled()
        XCTAssertEqual(final.tier, .full)
        XCTAssertEqual(final.sourceState, .active)
        await final.stop()
    }

    @MainActor
    func testBackgroundVisitCannotPassDamagedChoiceOrEraseEarlierFix() async throws {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        self.provider.emitFix()
        await self.waitUntil { manager.sunArcPresentationCoordinate != nil }
        self.clock.advance(by: 10)
        self.defaults.removeObject(forKey: "location.paused")
        self.provider.emitVisit()
        await self.waitUntil { manager.state == .idle }
        XCTAssertNil(manager.sunArcPresentationCoordinate)
        let payload = try self.pendingLocationPayload()
        XCTAssertTrue(payload.contains("solstone.location.fix"))
        XCTAssertFalse(payload.contains("solstone.location.visit"))
        XCTAssertEqual(manager.sourceState, .needsAttention)
        await manager.pause()
        let relaunched = self.makeManager()
        await relaunched.resumeIfEnabled()
        XCTAssertEqual(relaunched.sourceState, .paused)
        XCTAssertNil(relaunched.incompleteChoice)
        XCTAssertEqual(self.provider.startCallCount, 1)
    }

    @MainActor
    func testProviderGapAfterLosingPauseStopsWithoutAddingASegment() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        self.clock.advance(by: 10)
        self.defaults.removeObject(forKey: "location.paused")
        self.provider.emitGap()
        await self.waitUntil { manager.state == .idle }
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertFalse(self.mobileSegmentEngine.currentSources.contains(.location))
        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, 0)
    }

    @MainActor
    func testDamageDuringActivationCannotRepairItself() async throws {
        let held = try await self.holdResume(at: .observation)
        self.defaults.removeObject(forKey: "location.tier")
        held.release.open()
        await held.resumed.value
        XCTAssertEqual(held.manager.sourceState, .needsAttention)
        XCTAssertFalse(held.provider.isObserving)
        XCTAssertFalse(held.provider.isSustaining)
        XCTAssertFalse(self.mobileSegmentEngine.currentSources.contains(.location))
        XCTAssertNil(self.defaults.object(forKey: "location.tier"))
    }

    private func seedDamagedValue(_ value: Any?, forKey key: String) {
        // Replacing a Boolean with an equal integer can leave the original Boolean in defaults.
        self.defaults.removeObject(forKey: key)
        self.defaults.set(value, forKey: key)
        let stored = self.defaults.object(forKey: key)
        guard let value else {
            XCTAssertNil(stored, key)
            return
        }
        if type(of: value) == Int.self {
            guard let number = stored as? NSNumber else { return XCTFail("missing number for \(key)") }
            XCTAssertNotEqual(String(cString: number.objCType), "c", "expected integer for \(key) = \(value)")
        } else {
            XCTAssertNotNil(stored, key)
        }
    }

    @MainActor
    func testMalformedOnEndsInheritedAndWarmMonitoring() async throws {
        for warm in [false, true] {
            let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
            self.saveLocation()
            if !warm {
                self.seedDamagedValue("YES", forKey: "location.enabled")
                try await provider.startObservation(modes: [.visits, .significantChanges])
                await provider.beginBackgroundSustain()
            }
            let manager = LocationManager(
                provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
            )
            await manager.resumeIfEnabled()
            if warm {
                XCTAssertTrue(provider.isObserving)
                self.seedDamagedValue("YES", forKey: "location.enabled")
                provider.onFix?(MockLocationProvider.fix())
                await self.waitUntil { manager.state == .idle }
            }
            XCTAssertFalse(provider.isObserving)
            XCTAssertFalse(provider.isSustaining)
            XCTAssertEqual(provider.startCallCount, 1)
            XCTAssertEqual(manager.sourceState, .readyToSetUp)
            XCTAssertFalse(self.mobileSegmentEngine.currentSources.contains(.location))
            XCTAssertNil(manager.sunArcPresentationCoordinate)
        }
    }

    @MainActor
    func testDamageWinsOverInterruptedResumeAndPermissionFailure() async throws {
        for key in ["location.enabled", "location.paused"] {
            let held = try await self.holdResume(at: .observation)
            self.seedDamagedValue("YES", forKey: key)
            if key == "location.paused" { held.provider.capability = .whenInUse(accuracy: .full) }
            held.release.open()
            await held.resumed.value
            XCTAssertEqual(held.manager.sourceState, key == "location.enabled" ? .readyToSetUp : .needsAttention)
            XCTAssertEqual(held.manager.state, .idle)
            XCTAssertFalse(held.provider.isObserving)
            XCTAssertFalse(held.provider.isSustaining)
            XCTAssertFalse(self.mobileSegmentEngine.currentSources.contains(.location))
            XCTAssertEqual(self.defaults.object(forKey: key) as? String, "YES")
        }
    }

    private func saveLocation(tier: String = "balanced", paused: Bool = false) {
        self.defaults.set(true, forKey: "location.enabled")
        self.defaults.set(paused, forKey: "location.paused")
        self.defaults.set(tier, forKey: "location.tier")
    }

    @MainActor
    func testResumeIfEnabledRearmsWithoutPromptAndStartsObservation() async {
        self.saveLocation()
        self.provider.capability = .always(accuracy: .reduced)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.sourceState, .active)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.startCallCount, 1)
    }

    /// A process iOS starts for location while the launch check has stopped or held the app records
    /// nothing, ends the system monitoring that woke it, and keeps the owner's choice for later.
    @MainActor
    func testAStoppedOrHeldLaunchCheckStartsNoLocationSession() async {
        let ageSuite = "LocationManagerTests.age.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: ageSuite)?.removePersistentDomain(forName: ageSuite) }
        let ageStore = AgeSignalStore(suiteName: ageSuite)
        ageStore.saveOutcome(.stopped)
        self.saveLocation()
        self.provider.capability = .always(accuracy: .reduced)
        let manager = LocationManager(
            provider: self.provider,
            mobileSegmentEngine: self.mobileSegmentEngine,
            clock: self.clock,
            defaults: self.defaults,
            ageGate: AgeSignalGate(isEnabled: true, store: ageStore)
        )

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .idle)
        XCTAssertEqual(self.provider.startCallCount, 0)
        XCTAssertEqual(self.provider.stopCallCount, 1)
        XCTAssertTrue(self.defaults.bool(forKey: "location.enabled"))
    }

    /// A process iOS woke for location while the app is stopped or held has an idle manager; halting
    /// still ends the system monitoring that woke it, and keeps the owner's choice.
    @MainActor
    func testHaltingFromIdleEndsSystemMonitoringAndKeepsTheOwnersChoice() async {
        self.saveLocation()
        let manager = self.makeManager()
        XCTAssertEqual(manager.state, .idle)

        await manager.haltSystemMonitoring()

        XCTAssertEqual(self.provider.stopCallCount, 1)
        XCTAssertEqual(self.provider.endBackgroundSustainCallCount, 1)
        XCTAssertEqual(self.provider.startCallCount, 0)
        XCTAssertTrue(self.defaults.bool(forKey: "location.enabled"))
    }

    @MainActor
    func testResumeIfEnabledPausedRestoresPausedWithoutStarting() async {
        self.saveLocation(paused: true)
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.sourceState, .paused)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.startCallCount, 0)
    }

    /// 🔴 Declining the ios dialog is not a fault. The owner was asked and said no, so
    /// there is no evidence the permission was ever held. ⚠ The reason line and the
    /// recovery survive the word — both are drawn from the capability, not the state — so
    /// an owner who declined by accident still has a route back via ios settings.
    @MainActor
    func testDeclinedPermissionReadsReadyToSetUpAndKeepsItsRecovery() async {
        self.provider.capability = .denied
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(manager.sourceState, .readyToSetUp)
        XCTAssertNotNil(manager.sourceAttention)
        XCTAssertEqual(manager.recoveryActions, [.openSettings])

        let source = makeLocationSource(
            state: manager.sourceState,
            attention: manager.sourceAttention,
            isJournalPaired: true,
            subtextOverride: manager.sourceAttentionLine
        )
        XCTAssertNil(source.subtextOverride)
        XCTAssertNil(source.rowSubtext)
        XCTAssertEqual(source.voiceOverText, SourceVocabulary.sourceStateReadyToSetUpLabel)
    }

    /// 🔴 ⛔ Only an OUTRIGHT DECLINE softens. These three are insufficient-capability faults
    /// that `ready to set up` must never swallow, and the first version of this rule did:
    /// a device restriction and disabled location services mean the owner did not decline
    /// and *cannot* set it up, and a partial grant means they said yes, just not enough.
    @MainActor
    func testOnlyAnOutrightDeclineSoftens() async {
        for capability in [LocationCapability.restricted, .servicesDisabled] {
            self.provider.capability = capability
            let manager = self.makeManager()
            await manager.start(tier: .balanced)
            XCTAssertEqual(manager.sourceState, .needsAttention, "\(capability)")
        }

        // A partial grant: the owner allowed `always` but only at reduced accuracy, under a
        // tier that needs full. ⚠ The grant has to actually ARRIVE — a manager still waiting
        // on the always-upgrade prompt is `enrolling`, not a fault, and an earlier draft of
        // this test asserted against that window instead of the outcome.
        self.provider.capability = .notDetermined
        let partial = self.makeManager()
        await partial.start(tier: .full)
        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()
        self.provider.emitAuthorization(.always(accuracy: .reduced))
        await self.yieldToMainActor()
        XCTAssertEqual(partial.sourceState, .needsAttention)
    }

    /// ⛔ Once the owner HAS set location up, a missing permission is a genuine fault:
    /// something they enabled stopped working.
    @MainActor
    func testDeclinedPermissionIsStillAFaultOnceEnabled() async {
        self.saveLocation()
        self.provider.capability = .denied
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        XCTAssertEqual(manager.sourceState, .needsAttention)
    }

    /// An enabled source that is idle and unpaused still reads `off` — the owner's own
    /// choice is reported as a choice. ⛔ Only the absence of a record reads as never set up.
    @MainActor
    func testEnabledButIdleStillReadsOff() async {
        self.saveLocation()
        let manager = self.makeManager()

        XCTAssertEqual(manager.sourceState, .off)
    }

    @MainActor
    func testResumeIfNeverEnabledStaysReadyToSetUpAndEndsOrphans() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.sourceState, .readyToSetUp)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.startCallCount, 0)
    }

    @MainActor
    func testResumeIfEnabledNotDeterminedDoesNotRequestPermission() async {
        self.saveLocation()
        self.provider.capability = .notDetermined
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.startCallCount, 0)
    }

    @MainActor
    func testResumeIfEnabledDeniedDoesNotRequestPermission() async {
        self.saveLocation()
        self.provider.capability = .denied
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.startCallCount, 0)
    }

    @MainActor
    func testResumeIfEnabledWhenInUseForBalancedDoesNotRequestAlways() async {
        self.saveLocation()
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 0)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.startCallCount, 0)
    }

    @MainActor
    func testResumeIfEnabledNoopsWhenAlreadyActive() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        let startCallCount = self.provider.startCallCount

        await manager.resumeIfEnabled()

        XCTAssertEqual(self.provider.startCallCount, startCallCount)
    }

    @MainActor
    func testGapOnRevokeMidRunHasOnlyProviderEmittedFixes() async throws {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        self.provider.emitFix(MockLocationProvider.fix())
        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()
        self.clock.advance(by: 300)
        await self.yieldToMainActor()

        let summary = self.mobileSegmentUploader.summary(for: .location)
        XCTAssertEqual(summary.pendingCount, 1)
        let payload = try self.pendingLocationPayload()
        XCTAssertTrue(payload.contains("solstone.location.fix"))
    }

    @MainActor
    func testReadyToSetUpToEnrollingToActiveSourceState() async {
        let manager = self.makeManager()
        XCTAssertEqual(manager.sourceState, .readyToSetUp)

        await manager.start(tier: .light)
        XCTAssertEqual(manager.sourceState, .enrolling)

        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()
        XCTAssertEqual(manager.sourceState, .active)
    }

    @MainActor
    func testMatchToAllowedIsOnlyProgrammaticDowngradePath() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        self.provider.emitAuthorization(.whenInUse(accuracy: .reduced))
        await self.yieldToMainActor()

        XCTAssertEqual(manager.tier, .balanced)
        XCTAssertEqual(manager.recoveryActions, [.openSettings, .matchToAllowed(suggestedTier: .light)])

        await manager.matchToAllowed()

        XCTAssertEqual(manager.tier, .light)
        XCTAssertEqual(manager.sourceState, .active)
    }

    @MainActor
    func testPauseCancelsSegmentationAndBackgroundSustain() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)

        await manager.pause()
        self.clock.advance(by: 300)
        await self.yieldToMainActor()

        XCTAssertEqual(self.provider.stopCallCount, 1)
        XCTAssertEqual(self.provider.endBackgroundSustainCallCount, 1)
        XCTAssertEqual(self.mobileSegmentUploader.summary(for: .location).pendingCount, 0)
        XCTAssertEqual(manager.sourceState, .paused)
        XCTAssertNil(manager.sourceAttention)
        XCTAssertTrue(manager.recoveryActions.isEmpty)

        await manager.resume()

        XCTAssertEqual(manager.sourceState, .active)
    }

    @MainActor
    func testStopAfterTierRestartFailure() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        self.provider.startError = LocationManagerTestError.restartFailed

        await manager.changeTier(.full)
        guard case .error = manager.state else {
            return XCTFail("Expected error state")
        }
        await manager.stop()

        XCTAssertEqual(self.provider.endBackgroundSustainCallCount, 1)
        XCTAssertEqual(manager.state, .idle)
    }

    @MainActor
    func testActivateSessionEngineFailureStopsProviderAndLeavesErrorState() async throws {
        self.provider.capability = .always(accuracy: .full)
        let store = MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent("MobileSegment", isDirectory: true))
        store.testCreateActiveError = NSError(domain: "test", code: 99, userInfo: [NSLocalizedDescriptionKey: "simulated engine store error"])
        self.mobileSegmentUploader = MobileSegmentUploader(store: store, clock: self.clock)
        self.mobileSegmentEngine = MobileSegmentEngine(uploader: self.mobileSegmentUploader, clock: self.clock)
        let failingManager = self.makeManager()

        await failingManager.start(tier: .balanced)
        await self.yieldToMainActor()

        guard case .error = failingManager.state else {
            return XCTFail("Expected error state on engine failure, got \(failingManager.state)")
        }
        XCTAssertEqual(self.provider.stopCallCount, 1)
        XCTAssertFalse(self.defaults.bool(forKey: "location.enabled"))
    }

    @MainActor
    func testAttentionLineBelowChosenWhileActiveBelowTier() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()

        guard case .active = manager.state else {
            return XCTFail("Expected state to remain active")
        }
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttentionLine, LocationVocabulary.locationAttentionBelowChosen)
    }

    @MainActor
    func testAttentionLineDeniedWhileActiveAfterRevoke() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        self.provider.emitAuthorization(.denied)
        await self.yieldToMainActor()

        guard case .active = manager.state else {
            return XCTFail("Expected state to remain active")
        }
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttentionLine, LocationVocabulary.locationAttentionDenied)
    }

    @MainActor
    func testAttentionLineBelowChosenOnInsufficientError() async {
        self.saveLocation()
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttentionLine, LocationVocabulary.locationAttentionBelowChosen)
    }

    @MainActor
    func testAttentionLineRestrictedOnInsufficientError() async {
        self.saveLocation()
        self.provider.capability = .restricted
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttentionLine, LocationVocabulary.locationAttentionRestricted)
    }

    @MainActor
    func testAttentionLineServicesOffOnInsufficientError() async {
        self.saveLocation()
        self.provider.capability = .servicesDisabled
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttentionLine, LocationVocabulary.locationAttentionServicesOff)
    }

    @MainActor
    func testAttentionLineNotAllowedYetWhenEnabledAndNotDetermined() async {
        self.saveLocation()
        self.provider.capability = .notDetermined
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttentionLine, LocationVocabulary.locationAttentionNotAllowedYet)
    }

    @MainActor
    func testAttentionLineDeniedWhenEnabledAndDenied() async {
        self.saveLocation()
        self.provider.capability = .denied
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttentionLine, LocationVocabulary.locationAttentionDenied)
    }

    @MainActor
    func testAttentionLineNotRunningOnUnavailableError() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        self.provider.startError = LocationManagerTestError.restartFailed

        await manager.changeTier(.full)
        await self.yieldToMainActor()

        guard case .error(.unavailable) = manager.state else {
            return XCTFail("Expected .error(.unavailable) state")
        }
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertEqual(manager.sourceAttentionLine, LocationVocabulary.locationAttentionNotRunning)
    }

    @MainActor
    func testUnavailableErrorNeverLeaksRawSwiftErrorText() async {
        let sentinelError = NSError(
            domain: "TestDomain",
            code: 99,
            userInfo: [NSLocalizedDescriptionKey: "INTERNAL_SENTINEL_42"]
        )
        self.provider.capability = .always(accuracy: .full)
        self.provider.startError = sentinelError
        let startFailManager = self.makeManager()
        await startFailManager.start(tier: .balanced)
        await self.yieldToMainActor()

        XCTAssertEqual(startFailManager.sourceState, .needsAttention)
        XCTAssertEqual(startFailManager.sourceAttention?.message, LocationVocabulary.locationAttentionNotRunning)
        XCTAssertFalse(startFailManager.sourceAttention?.message.contains("INTERNAL_SENTINEL_42") ?? true)
        XCTAssertFalse(startFailManager.sourceAttention?.message.contains("TestDomain") ?? true)

        // Restart path (changeTier) also sanitizes raw errors.
        self.provider.startError = nil
        let restartFailManager = self.makeManager()
        await restartFailManager.start(tier: .balanced)
        self.provider.startError = sentinelError
        await restartFailManager.changeTier(.full)
        await self.yieldToMainActor()

        XCTAssertEqual(restartFailManager.sourceAttention?.message, LocationVocabulary.locationAttentionNotRunning)
        XCTAssertFalse(restartFailManager.sourceAttention?.message.contains("INTERNAL_SENTINEL_42") ?? true)
        XCTAssertFalse(restartFailManager.sourceAttention?.message.contains("TestDomain") ?? true)
    }

    @MainActor
    func testChangeTierSatisfiedFromRelaunchErrorStartsSession() async {
        self.saveLocation()
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(self.provider.startCallCount, 0)

        let initialRequestAlways = self.provider.requestAlwaysCallCount
        let initialBeginBackgroundSustain = self.provider.beginBackgroundSustainCallCount

        await manager.changeTier(.light)

        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }
        XCTAssertEqual(self.provider.startCallCount, 1)
        XCTAssertEqual(self.provider.currentStartedModes, LocationTier.light.modes)
        XCTAssertEqual(self.provider.beginBackgroundSustainCallCount, initialBeginBackgroundSustain)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, initialRequestAlways)
    }

    @MainActor
    func testChangeTierSatisfiedFromDeclineWaitErrorStartsSession() async {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 1)
        await self.waitForPendingSleeperCount(1)

        self.clock.advance(by: 11)
        await self.yieldToMainActor()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(self.provider.startCallCount, 0)

        let initialRequestAlways = self.provider.requestAlwaysCallCount
        let initialBeginBackgroundSustain = self.provider.beginBackgroundSustainCallCount

        await manager.changeTier(.light)

        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }
        XCTAssertEqual(self.provider.startCallCount, 1)
        XCTAssertEqual(self.provider.currentStartedModes, LocationTier.light.modes)
        XCTAssertEqual(self.provider.beginBackgroundSustainCallCount, initialBeginBackgroundSustain)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, initialRequestAlways)
    }

    @MainActor
    func testChangeTierUnsatisfiedFromDeclineWaitErrorStaysError() async {
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.start(tier: .balanced)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 1)
        await self.waitForPendingSleeperCount(1)

        self.clock.advance(by: 11)
        await self.yieldToMainActor()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(self.provider.startCallCount, 0)

        let initialRequestAlways = self.provider.requestAlwaysCallCount
        let initialStartCallCount = self.provider.startCallCount

        await manager.changeTier(.full)

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(self.provider.requestAlwaysCallCount, initialRequestAlways)
        XCTAssertEqual(self.provider.startCallCount, initialStartCallCount)
    }

    @MainActor
    func testChangeTierUnsatisfiedFromRelaunchErrorStaysError() async {
        self.saveLocation()
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(self.provider.startCallCount, 0)

        await manager.changeTier(.full)

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.startCallCount, 0)
    }

    @MainActor
    func testChangeTierDoesNotStartWhenOffPausedOrStarting() async {
        self.saveLocation()
        self.provider.capability = .whenInUse(accuracy: .full)
        let offManager = self.makeManager()

        await offManager.changeTier(.light)

        XCTAssertEqual(offManager.state, .idle)
        XCTAssertEqual(self.provider.startCallCount, 0)

        self.saveLocation(paused: true)
        self.provider.capability = .always(accuracy: .full)
        let pausedManager = self.makeManager()

        await pausedManager.resumeIfEnabled()

        XCTAssertEqual(pausedManager.state, .idle)
        XCTAssertEqual(pausedManager.sourceState, .paused)
        XCTAssertEqual(self.provider.startCallCount, 0)

        await pausedManager.changeTier(.light)

        XCTAssertEqual(pausedManager.state, .idle)
        XCTAssertEqual(pausedManager.sourceState, .paused)
        XCTAssertEqual(self.provider.startCallCount, 0)

        self.provider.capability = .notDetermined
        let startingManager = self.makeManager()

        await startingManager.start(tier: .light)
        XCTAssertEqual(startingManager.sourceState, .enrolling)

        await startingManager.changeTier(.balanced)

        XCTAssertEqual(startingManager.state, .starting)
        XCTAssertEqual(self.provider.startCallCount, 0)
        XCTAssertEqual(self.provider.requestWhenInUseCallCount, 1)
    }

    @MainActor
    func testMatchToAllowedFromRelaunchErrorStartsSessionOnce() async {
        self.saveLocation()
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(self.provider.startCallCount, 0)

        await manager.matchToAllowed()

        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }
        XCTAssertEqual(self.provider.startCallCount, 1)
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
        XCTAssertEqual(self.provider.currentStartedModes, LocationTier.light.modes)
    }

    @MainActor
    func testMatchToAllowedFromRelaunchErrorDoesNotStartAgainWhenActivationThrows() async {
        self.saveLocation()
        self.provider.capability = .whenInUse(accuracy: .full)
        let manager = self.makeManager()

        await manager.resumeIfEnabled()

        XCTAssertEqual(manager.state, .error(.capabilityInsufficient))
        XCTAssertEqual(self.provider.startCallCount, 0)

        self.provider.startError = LocationManagerTestError.restartFailed

        await manager.matchToAllowed()

        XCTAssertEqual(self.provider.startCallCount, 1)
        guard case .error(.unavailable) = manager.state else {
            return XCTFail("Expected .error(.unavailable) state")
        }
        XCTAssertEqual(self.provider.requestAlwaysCallCount, 0)
    }

    @MainActor
    func testChangeTierSatisfiedRecoversFromUnavailableError() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        self.provider.startError = LocationManagerTestError.restartFailed

        await manager.changeTier(.full)

        guard case .error(.unavailable) = manager.state else {
            return XCTFail("Expected .error(.unavailable) state")
        }

        self.provider.startError = nil
        let startCallCountBefore = self.provider.startCallCount

        await manager.changeTier(.balanced)

        guard case .active = manager.state else {
            return XCTFail("Expected active state")
        }
        XCTAssertEqual(self.provider.startCallCount, startCallCountBefore + 1)
        XCTAssertEqual(self.provider.currentStartedModes, LocationTier.balanced.modes)
    }

    @MainActor
    func testAttentionLineNilWhenSatisfiedOrPaused() async {
        self.provider.capability = .always(accuracy: .full)
        let manager = self.makeManager()
        await manager.start(tier: .balanced)
        await self.yieldToMainActor()

        XCTAssertEqual(manager.sourceState, .active)
        XCTAssertNil(manager.sourceAttentionLine)

        await manager.pause()

        XCTAssertEqual(manager.sourceState, .paused)
        XCTAssertNil(manager.sourceAttentionLine)
    }

    @MainActor
    func testMakeHomeSourceBundleNamesNeedsAttentionLines() async {
        let observerManager = ObserverManager(
            recorder: MockObserverRecorder(),
            mobileSegmentEngine: self.mobileSegmentEngine,
            journalEvents: self.mobileSegmentUploader.journalEvents,
            defaults: self.defaults
        )
        observerManager.state = .error(.diskFull)

        self.provider.capability = .always(accuracy: .full)
        let locationManager = self.makeManager()
        await locationManager.start(tier: .balanced)
        await self.yieldToMainActor()
        self.provider.emitAuthorization(.whenInUse(accuracy: .full))
        await self.yieldToMainActor()

        let screencastRoot = self.tempDirectory.appendingPathComponent("screencast-\(UUID().uuidString)", isDirectory: true)
        let screencastManager = ScreencastManager(rootURL: screencastRoot)
        screencastManager.state = .needsAttention(.storageLow)

        let pauseState = ObserverSourcePauseState()

        let bundle = makeHomeSourceBundle(
            isJournalPaired: true,
            observerManager: observerManager,
            observerSourcePauseState: pauseState,
            locationManager: locationManager,
            screencastManager: screencastManager,
            watchLane: .unsupported
        )

        XCTAssertEqual(bundle.audio.subtextOverride, SourceVocabulary.audioAttentionStorageFull)
        XCTAssertEqual(bundle.location.subtextOverride, LocationVocabulary.locationAttentionBelowChosen)
        XCTAssertEqual(bundle.screencast.subtextOverride, SourceVocabulary.screencastAttentionStorageLow)

        XCTAssertEqual(bundle.audio.voiceOverText, "\(SourceVocabulary.needsAttention). \(SourceVocabulary.audioAttentionStorageFull)")
        XCTAssertEqual(bundle.location.voiceOverText, "\(SourceVocabulary.needsAttention). \(LocationVocabulary.locationAttentionBelowChosen)")
        XCTAssertEqual(bundle.screencast.voiceOverText, "\(SourceVocabulary.needsAttention). \(SourceVocabulary.screencastAttentionStorageLow)")
        XCTAssertNil(bundle.watch)
    }

    // MARK: - Phase 1 Startup & Foreground Unblock Tests

    @MainActor
    func testLiveLocationProviderOffMainServicesEnabledGenerationOrderingAndDelegateEmission() async throws {
        // 1. currentCapability() never invokes servicesEnabled synchronously; refreshServicesEnabled() runs off-main
        //    and updates LocationManager.sharingGrant == .servicesDisabled + .error(.capabilityInsufficient)
        //    on both resumeIfEnabled() and start(tier:).
        let calls = OSAllocatedUnfairLock<(count: Int, offMain: [Bool])>(initialState: (0, []))
        let liveProvider = LiveLocationProvider(
            servicesEnabled: {
                calls.withLock {
                    $0.count += 1
                    $0.offMain.append(!Thread.isMainThread)
                }
                return false
            },
            refreshOnInit: false
        )

        _ = liveProvider.currentCapability()
        XCTAssertEqual(calls.withLock { $0.count }, 0, "currentCapability() must not call servicesEnabled synchronously")

        self.saveLocation()
        let resumeManager = LocationManager(
            provider: liveProvider,
            mobileSegmentEngine: self.mobileSegmentEngine,
            clock: self.clock,
            defaults: self.defaults
        )
        XCTAssertEqual(calls.withLock { $0.count }, 0)
        await resumeManager.resumeIfEnabled()
        XCTAssertEqual(resumeManager.sharingGrant, .servicesDisabled)
        XCTAssertEqual(resumeManager.state, .error(.capabilityInsufficient))
        XCTAssertGreaterThanOrEqual(calls.withLock { $0.count }, 1)
        XCTAssertTrue(calls.withLock { $0.offMain.allSatisfy { $0 } })

        let callsBeforeStart = calls.withLock { $0.count }
        let startManager = LocationManager(
            provider: liveProvider,
            mobileSegmentEngine: self.mobileSegmentEngine,
            clock: self.clock,
            defaults: self.defaults
        )
        await startManager.start(tier: .balanced)
        XCTAssertEqual(startManager.sharingGrant, .servicesDisabled)
        XCTAssertEqual(startManager.state, .error(.capabilityInsufficient))
        XCTAssertGreaterThan(calls.withLock { $0.count }, callsBeforeStart)
        XCTAssertTrue(calls.withLock { $0.offMain.allSatisfy { $0 } })

        // 2. Drops stale out-of-order refreshServicesEnabled() results.
        let slowEntered = DispatchSemaphore(value: 0)
        let slowRelease = DispatchSemaphore(value: 0)
        let orderIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let orderedProvider = LiveLocationProvider(
            servicesEnabled: {
                let n = orderIndex.withLock { v -> Int in v += 1; return v }
                if n == 1 {
                    slowEntered.signal()
                    XCTAssertEqual(slowRelease.wait(timeout: .now() + 10), .success)
                    return false
                }
                return true
            },
            refreshOnInit: false
        )
        let slowRefresh = Task { await orderedProvider.refreshServicesEnabled() }
        let entered = await TestSemaphore.wait(slowEntered, timeout: .now() + 5)
        XCTAssertEqual(entered, .success)
        let newerCapability = await orderedProvider.refreshServicesEnabled()
        XCTAssertNotEqual(newerCapability, .servicesDisabled)
        slowRelease.signal()
        _ = await slowRefresh.value
        XCTAssertNotEqual(orderedProvider.currentCapability(), .servicesDisabled, "stale false must not overwrite newer true")

        // 3. locationManagerDidChangeAuthorization still emits onAuthorizationChanged even when servicesEnabled stays true.
        let emitted = OSAllocatedUnfairLock<[LocationCapability]>(initialState: [])
        let delegateProvider = LiveLocationProvider(
            servicesEnabled: { true },
            refreshOnInit: false
        )
        // Drain CLLocationManager's automatic initial delegate callback before installing the test observer.
        await self.yieldToMainActor()
        _ = await delegateProvider.refreshServicesEnabled()
        delegateProvider.onAuthorizationChanged = { cap in
            emitted.withLock { $0.append(cap) }
        }
        delegateProvider.locationManagerDidChangeAuthorization(CLLocationManager())
        for _ in 0..<50 where emitted.withLock({ $0.isEmpty }) {
            await self.yieldToMainActor()
        }
        XCTAssertEqual(emitted.withLock { $0.count }, 1)
    }

    @MainActor
    func testLocationManagerLifecycleGenerationGuardsMidAwaitInterruptions() async {
        // Negative twin: uninterrupted resumeIfEnabled() starts observation once.
        do {
            self.saveLocation()
            let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
            let manager = LocationManager(
                provider: provider,
                mobileSegmentEngine: self.mobileSegmentEngine,
                clock: self.clock,
                defaults: self.defaults
            )
            await manager.resumeIfEnabled()
            XCTAssertEqual(provider.startCallCount, 1)
            guard case .active = manager.state else { return XCTFail("expected active state") }
            await manager.stop()
        }

        // Interrupting resumeIfEnabled() mid-refresh with stop() or pause() prevents observation from starting.
        for action in ["stop", "pause"] {
            self.saveLocation()
            let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
            let manager = LocationManager(
                provider: provider,
                mobileSegmentEngine: self.mobileSegmentEngine,
                clock: self.clock,
                defaults: self.defaults
            )
            let entered = LocationAsyncGate()
            let release = LocationAsyncGate()
            provider.onRefresh = {
                entered.open()
                await release.wait()
                return .always(accuracy: .full)
            }

            let resumeTask = Task { await manager.resumeIfEnabled() }
            await entered.wait()
            if action == "stop" {
                await manager.stop()
            } else {
                await manager.pause()
            }
            release.open()
            await resumeTask.value
            XCTAssertEqual(provider.startCallCount, 0, "\(action) during resumeIfEnabled() must prevent observation start")
            XCTAssertEqual(manager.state, .idle)
        }

        // Concurrent start(tier:) arriving mid-resumeIfEnabled() supersedes resumeIfEnabled() cleanly (starts once, not twice).
        do {
            self.saveLocation()
            let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
            let manager = LocationManager(
                provider: provider,
                mobileSegmentEngine: self.mobileSegmentEngine,
                clock: self.clock,
                defaults: self.defaults
            )
            let entered = LocationAsyncGate()
            let release = LocationAsyncGate()
            let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
            provider.onRefresh = {
                let n = callIndex.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    entered.open()
                    await release.wait()
                }
                return .always(accuracy: .full)
            }

            let resumeTask = Task { await manager.resumeIfEnabled() }
            await entered.wait()
            // Concurrent start(tier: .light) bumps lifecycleGeneration and activates immediately.
            await manager.start(tier: .light)
            XCTAssertEqual(provider.startCallCount, 1)
            XCTAssertEqual(manager.tier, .light)
            release.open()
            await resumeTask.value
            XCTAssertEqual(provider.startCallCount, 1, "superseded resumeIfEnabled() must not double-start observation")
            await manager.stop()
        }

        // Interrupting start(tier:) mid-refresh with stop() or pause() prevents observation from starting.
        for action in ["stop", "pause"] {
            let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
            let manager = LocationManager(
                provider: provider,
                mobileSegmentEngine: self.mobileSegmentEngine,
                clock: self.clock,
                defaults: self.defaults
            )
            let entered = LocationAsyncGate()
            let release = LocationAsyncGate()
            provider.onRefresh = {
                entered.open()
                await release.wait()
                return .always(accuracy: .full)
            }

            let startTask = Task { await manager.start(tier: .balanced) }
            await entered.wait()
            if action == "stop" {
                await manager.stop()
            } else {
                await manager.pause()
            }
            release.open()
            await startTask.value
            XCTAssertEqual(provider.startCallCount, 0, "\(action) during start(tier:) must prevent observation start")
            XCTAssertEqual(manager.state, .idle)
        }
    }

    private enum StartStep: CaseIterable {
        case sustain, observation, segment
    }

    /// A resume held at one of its waits. The state is still idle there.
    @MainActor
    private func holdResume(at step: StartStep) async throws -> (
        manager: LocationManager, provider: SuspendingLocationProvider, release: LocationAsyncGate, resumed: Task<Void, Never>
    ) {
        self.saveLocation(tier: "full")
        let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
        let engine = MobileSegmentEngine(uploader: self.mobileSegmentUploader, clock: self.clock)
        self.mobileSegmentEngine = engine
        let manager = LocationManager(
            provider: provider, mobileSegmentEngine: engine, clock: self.clock, defaults: self.defaults
        )
        let entered = LocationAsyncGate()
        let release = LocationAsyncGate()
        let hold: @Sendable () async -> Void = {
            entered.open()
            await release.wait()
        }
        switch step {
        case .sustain:
            provider.onBeginSustain = hold
        case .observation:
            provider.onStart = hold
        case .segment:
            _ = try await engine.startAudio(mode: .meeting)
            engine.rotateAudio = { _, _ in
                await hold()
                return nil
            }
        }
        let resumed = Task { await manager.resumeIfEnabled() }
        await entered.wait()
        provider.onBeginSustain = nil
        provider.onStart = nil
        XCTAssertEqual(manager.state, .idle)
        return (manager, provider, release, resumed)
    }

    @MainActor
    func testPauseStopOrHaltDuringAStartLeavesLocationOff() async throws {
        for step in StartStep.allCases {
            for action in ["pause", "stop", "halt"] {
                let held = try await self.holdResume(at: step)
                switch action {
                case "pause": await held.manager.pause()
                case "stop": await held.manager.stop()
                default: await held.manager.haltSystemMonitoring()
                }
                XCTAssertFalse(held.provider.isObserving, "\(action) at \(step) takes effect at once")
                XCTAssertFalse(held.provider.isSustaining, "\(action) at \(step) takes effect at once")

                held.release.open()
                await held.resumed.value
                XCTAssertEqual(held.manager.state, .idle, "\(action) at \(step)")
                XCTAssertFalse(held.provider.isObserving, "\(action) at \(step)")
                XCTAssertFalse(held.provider.isSustaining, "\(action) at \(step)")
                XCTAssertFalse(self.mobileSegmentEngine.currentSources.contains(.location), "\(action) at \(step)")
                XCTAssertEqual(self.defaults.bool(forKey: "location.paused"), action == "pause", "\(action) at \(step)")
                XCTAssertTrue(self.defaults.bool(forKey: "location.enabled"))

                let relaunched = SuspendingLocationProvider(capability: .always(accuracy: .full))
                let next = LocationManager(
                    provider: relaunched, mobileSegmentEngine: self.mobileSegmentEngine,
                    clock: self.clock, defaults: self.defaults
                )
                if action == "pause" {
                    await next.resumeIfEnabled()
                    XCTAssertEqual(relaunched.startCallCount, 0, "a relaunch stays paused, \(step)")
                }
                await self.mobileSegmentEngine.stopAudio(finalized: nil)
            }
        }
    }

    @MainActor
    func testAStartAfterAPauseWinsOverTheOlderStart() async throws {
        for step in StartStep.allCases {
            let held = try await self.holdResume(at: step)
            await held.manager.pause()
            let newer = Task { await held.manager.start(tier: .light) }
            await self.waitUntil { held.manager.tier == .light }
            held.release.open()
            await held.resumed.value
            await newer.value
            guard case .active = held.manager.state else {
                XCTFail("expected active after \(step), got \(held.manager.state)")
                continue
            }
            XCTAssertTrue(held.provider.isObserving, "\(step)")
            XCTAssertEqual(held.provider.modes, LocationTier.light.modes, "\(step)")
            XCTAssertFalse(held.provider.isSustaining, "a tier without background use holds none, \(step)")
            XCTAssertTrue(self.mobileSegmentEngine.currentSources.contains(.location), "\(step)")
            XCTAssertFalse(self.defaults.bool(forKey: "location.paused"), "\(step)")
            XCTAssertEqual(held.manager.sourceState, .active, "\(step)")
            await held.manager.stop()
            await self.mobileSegmentEngine.stopAudio(finalized: nil)
        }
    }

    @MainActor
    func testASecondStopReturnsOnlyOnceLocationIsOff() async {
        let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
        let manager = LocationManager(
            provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
        )
        await manager.start(tier: .full)
        let entered = LocationAsyncGate()
        let release = LocationAsyncGate()
        provider.onStop = {
            entered.open()
            await release.wait()
        }
        let first = Task { await manager.stop() }
        await entered.wait()
        var isDone = false
        let second = Task {
            await manager.stop()
            isDone = true
        }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(isDone, "the first stop is still at work")
        release.open()
        await first.value
        await second.value
        XCTAssertFalse(provider.isObserving)
    }

    @MainActor
    func testResumeWhileAStopIsStillFinishingTurnsLocationBackOn() async {
        let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
        let manager = LocationManager(
            provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
        )
        await manager.start(tier: .full)
        let entered = LocationAsyncGate()
        let release = LocationAsyncGate()
        provider.onStop = {
            entered.open()
            await release.wait()
        }
        let paused = Task { await manager.pause() }
        await entered.wait()
        provider.onStop = nil
        let resumed = Task { await manager.resume() }
        await self.waitUntil { !self.defaults.bool(forKey: "location.paused") }
        release.open()
        await paused.value
        await resumed.value
        XCTAssertEqual(manager.sourceState, .active)
        XCTAssertTrue(provider.isObserving)
        XCTAssertFalse(self.defaults.bool(forKey: "location.paused"))
        guard case .active = manager.state else { return }

        // Pause, resume, pause: the last one wins, though the first is still finishing.
        let enteredAgain = LocationAsyncGate()
        let releaseAgain = LocationAsyncGate()
        provider.onStop = {
            enteredAgain.open()
            await releaseAgain.wait()
        }
        let first = Task { await manager.pause() }
        await enteredAgain.wait()
        provider.onStop = nil
        let waiting = Task { await manager.resume() }
        await self.waitUntil { !self.defaults.bool(forKey: "location.paused") }
        let last = Task { await manager.pause() }
        await self.waitUntil { self.defaults.bool(forKey: "location.paused") }
        releaseAgain.open()
        await first.value
        await waiting.value
        await last.value
        XCTAssertEqual(manager.sourceState, .paused)
        XCTAssertFalse(provider.isObserving)
        XCTAssertTrue(self.defaults.bool(forKey: "location.paused"))
    }

    @MainActor
    func testAStartMadeDuringAHaltKeepsRunning() async {
        let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
        let manager = LocationManager(
            provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
        )
        let entered = LocationAsyncGate()
        let release = LocationAsyncGate()
        provider.onStop = {
            entered.open()
            await release.wait()
        }
        let halted = Task { await manager.haltSystemMonitoring() }
        await entered.wait()
        provider.onStop = nil
        await manager.start(tier: .full)
        release.open()
        await halted.value
        XCTAssertEqual(manager.sourceState, .active)
        XCTAssertTrue(provider.isObserving)
        XCTAssertTrue(provider.isSustaining)
        await manager.stop()
    }

    @MainActor
    func testPauseDuringATierChangeLeavesLocationOff() async {
        let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
        let manager = LocationManager(
            provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
        )
        await manager.start(tier: .balanced)
        let entered = LocationAsyncGate()
        let release = LocationAsyncGate()
        provider.onStart = {
            entered.open()
            await release.wait()
        }
        let changed = Task { await manager.changeTier(.full) }
        await entered.wait()
        provider.onStart = nil
        await manager.pause()
        XCTAssertFalse(provider.isObserving)
        release.open()
        _ = await changed.value
        XCTAssertFalse(provider.isObserving)
        XCTAssertFalse(provider.isSustaining)
        XCTAssertEqual(manager.sourceState, .paused)
        XCTAssertEqual(manager.tier, .full)

        await manager.resume()
        XCTAssertEqual(manager.sourceState, .active)
        XCTAssertEqual(provider.modes, LocationTier.full.modes)
    }

    @MainActor
    func testPauseWhileMatchingTheTierLeavesLocationOff() async {
        let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
        let manager = LocationManager(
            provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
        )
        await manager.start(tier: .balanced)
        let entered = LocationAsyncGate()
        let release = LocationAsyncGate()
        provider.onStart = {
            entered.open()
            await release.wait()
        }
        let matched = Task { await manager.matchToAllowed() }
        await entered.wait()
        provider.onStart = nil
        let paused = Task { await manager.pause() }
        await self.waitUntil { self.defaults.bool(forKey: "location.paused") }
        await paused.value
        release.open()
        await matched.value
        XCTAssertEqual(manager.sourceState, .paused)
        XCTAssertFalse(provider.isObserving)
        XCTAssertTrue(self.defaults.bool(forKey: "location.paused"))
    }

    @MainActor
    func testATierPickedDuringAStartIsTheOneThatRuns() async throws {
        for step in StartStep.allCases {
            let held = try await self.holdResume(at: step)
            await held.manager.changeTier(.light)
            held.release.open()
            await held.resumed.value
            XCTAssertEqual(held.manager.sourceState, .active, "\(step)")
            XCTAssertEqual(held.manager.tier, .light)
            XCTAssertEqual(held.provider.modes, LocationTier.light.modes, "\(step)")
            XCTAssertFalse(held.provider.isSustaining, "\(step)")
            await held.manager.stop()
            await self.mobileSegmentEngine.stopAudio(finalized: nil)
        }
    }

    @MainActor
    func testLaunchDuringRecoveryTeardownKeepsTheExplicitPermissionRequest() async {
        self.saveLocation(tier: "full")
        self.defaults.removeObject(forKey: "location.paused")
        let provider = SuspendingLocationProvider(capability: .whenInUse(accuracy: .full))
        let manager = LocationManager(
            provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
        )
        let entered = LocationAsyncGate()
        let release = LocationAsyncGate()
        provider.onStop = {
            entered.open()
            await release.wait()
        }
        let recovery = Task { await manager.confirmRecovery(tier: .full) }
        await entered.wait()
        provider.onStop = nil
        // A launch wake and foreground recheck arrive while inherited modes drain.
        await manager.resumeIfEnabled()
        await manager.holdIncompleteChoice()
        XCTAssertEqual(provider.requestAlwaysCallCount, 0)
        release.open()
        await recovery.value
        XCTAssertEqual(provider.requestAlwaysCallCount, 1)
        XCTAssertEqual(provider.startCallCount, 0)
        provider.capability = .always(accuracy: .full)
        provider.onAuthorizationChanged?(provider.capability)
        await self.waitUntil { manager.sourceState == .active }
        XCTAssertEqual(provider.startCallCount, 1)
        XCTAssertEqual(provider.modes, [.liveUpdates, .significantChanges])
        await manager.stop()
    }

    @MainActor
    func testAnAutomaticResumeDuringAStopWaitsForIt() async {
        for paused in [false, true] {
            self.defaults.removePersistentDomain(forName: self.suiteName)
            let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
            let manager = LocationManager(
                provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
            )
            await manager.start(tier: .full)
            let entered = LocationAsyncGate()
            let release = LocationAsyncGate()
            provider.onStop = {
                entered.open()
                await release.wait()
            }
            let stopped = Task { paused ? await manager.pause() : await manager.stop() }
            await entered.wait()
            provider.onStop = nil
            let resumed = Task { await manager.resumeIfEnabled() }
            await self.yieldToMainActor()
            release.open()
            await stopped.value
            await resumed.value
            XCTAssertEqual(manager.sourceState, paused ? .paused : .active)
            XCTAssertEqual(provider.isObserving, !paused)
            await manager.stop()
        }
    }

    @MainActor
    func testLocationWithoutASegmentIsNotShownAsOn() async {
        let provider = SuspendingLocationProvider(capability: .always(accuracy: .full))
        let manager = LocationManager(
            provider: provider, mobileSegmentEngine: self.mobileSegmentEngine, clock: self.clock, defaults: self.defaults
        )
        await manager.start(tier: .full)
        self.mobileSegmentEngine.onLocationStartFailed?()
        await self.waitUntil { manager.sourceState == .needsAttention }
        XCTAssertEqual(manager.sourceState, .needsAttention)
        XCTAssertFalse(provider.isObserving)
        XCTAssertFalse(provider.isSustaining)
        await manager.start(tier: .full)
        XCTAssertEqual(manager.sourceState, .active)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "timed out")
    }

    @MainActor
    func testASecondResumeJoinsTheOneInProgress() async throws {
        let held = try await self.holdResume(at: .observation)
        await held.manager.resumeIfEnabled()
        held.release.open()
        await held.resumed.value
        XCTAssertEqual(held.provider.startCallCount, 1)
        XCTAssertTrue(held.provider.isObserving)
        XCTAssertEqual(held.manager.sourceState, .active)
        await held.manager.stop()
    }

    @MainActor
    private func makeManager() -> LocationManager {
        LocationManager(
            provider: self.provider,
            mobileSegmentEngine: self.mobileSegmentEngine,
            clock: self.clock,
            defaults: self.defaults
        )
    }

    @MainActor
    private func yieldToMainActor() async {
        try? await Task.sleep(for: .milliseconds(20))
    }

    @MainActor
    private func waitForPendingSleeperCount(
        _ count: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        // Returns as soon as the count matches; the bound only matters on a loaded host.
        for _ in 0..<100 {
            if self.clock.pendingSleeperCount == count { return }
            await self.yieldToMainActor()
        }
        XCTAssertEqual(self.clock.pendingSleeperCount, count, file: file, line: line)
    }

    @MainActor
    private func pendingLocationManifest() throws -> MobileSegmentManifest {
        let directory = try XCTUnwrap(try self.mobileSegmentDirectories(lifecycle: "pending").first)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            MobileSegmentManifest.self,
            from: Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        )
    }

    @MainActor
    private func pendingLocationPayload() throws -> String {
        let directory = try XCTUnwrap(try self.mobileSegmentDirectories(lifecycle: "pending").first)
        return String(
            decoding: try Data(contentsOf: directory.appendingPathComponent("location.jsonl")),
            as: UTF8.self
        )
    }

    @MainActor
    private func assertHeaderOnlyGapPayload(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let payload = try self.pendingLocationPayload()
        XCTAssertEqual(payload.split(separator: "\n").count, 1, file: file, line: line)
        XCTAssertTrue(payload.contains("solstone.location.segment"), file: file, line: line)
        XCTAssertTrue(payload.contains(#""gap":true"#), file: file, line: line)
        XCTAssertTrue(payload.contains(#""fix_count":0"#), file: file, line: line)
        XCTAssertFalse(payload.contains("solstone.location.fix"), file: file, line: line)
        XCTAssertFalse(payload.contains("solstone.location.visit"), file: file, line: line)
    }

    @MainActor
    private func emptyTombstoneCount() throws -> Int {
        let directory = self.tempDirectory
            .appendingPathComponent("MobileSegment", isDirectory: true)
            .appendingPathComponent("tombstones", isDirectory: true)
            .appendingPathComponent("empty", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .count
    }

    @MainActor
    private func mobileSegmentDirectories(lifecycle: String) throws -> [URL] {
        let directory = self.tempDirectory
            .appendingPathComponent("MobileSegment", isDirectory: true)
            .appendingPathComponent(lifecycle, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey]
        ).filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }
}

private enum LocationManagerTestError: Error {
    case restartFailed
}

private nonisolated final class LocationAsyncGate: @unchecked Sendable {
    private struct State {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func open() {
        let waiters = self.state.withLock { s -> [CheckedContinuation<Void, Never>] in
            guard !s.opened else { return [] }
            s.opened = true
            let copy = s.waiters
            s.waiters.removeAll()
            return copy
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait(file: StaticString = #filePath, line: UInt = #line) async {
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard !self.state.withLock({ $0.opened }) else { return }
            XCTFail("location gate timed out", file: file, line: line)
            self.open()
        }
        defer { timeout.cancel() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = self.state.withLock { s -> Bool in
                if s.opened { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

@MainActor
private final class SuspendingLocationProvider: LocationProviding {
    var onAuthorizationChanged: (@Sendable (LocationCapability) -> Void)?
    var onFix: (@Sendable (LocationFix) -> Void)?
    var onVisit: (@Sendable (LocationVisit) -> Void)?
    var onGap: (@Sendable (LocationGapReason) -> Void)?

    var capability: LocationCapability
    var startCallCount = 0
    var requestAlwaysCallCount = 0
    var onRefresh: (@Sendable () async -> LocationCapability)?
    var onBeginSustain: (@Sendable () async -> Void)?
    var onStart: (@Sendable () async -> Void)?
    var onStop: (@Sendable () async -> Void)?
    private(set) var isObserving = false
    private(set) var isSustaining = false
    private(set) var modes: Set<LocationObservationMode> = []

    init(capability: LocationCapability) {
        self.capability = capability
    }

    func currentCapability() -> LocationCapability { self.capability }

    func refreshServicesEnabled() async -> LocationCapability {
        if let onRefresh = self.onRefresh {
            let cap = await onRefresh()
            self.capability = cap
            return cap
        }
        return self.capability
    }

    func requestWhenInUseAuthorization() {}
    func requestAlwaysAuthorization() { self.requestAlwaysCallCount += 1 }
    func startObservation(modes: Set<LocationObservationMode>) async throws {
        self.startCallCount += 1
        self.isObserving = true
        self.modes.formUnion(modes)
        await self.onStart?()
        self.isObserving = true // a wait inside the start ends with location on, as Core Location's does
    }
    func stopObservation() async {
        self.isObserving = false
        self.modes.removeAll()
        await self.onStop?()
    }
    func beginBackgroundSustain() async {
        await self.onBeginSustain?()
        self.isSustaining = true
    }
    func endBackgroundSustain() async { self.isSustaining = false }
}
