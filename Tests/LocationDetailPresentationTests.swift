// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class LocationDetailPresentationTests: XCTestCase {
    func testDeliverySummaryBranches() {
        XCTAssertEqual(
            LocationDetailPresentation.deliverySummary(pending: 2),
            LocationDeliverySummary(line: LocationVocabulary.deliverySending(count: 2))
        )
        XCTAssertEqual(
            LocationDetailPresentation.deliverySummary(pending: 0),
            LocationDeliverySummary(line: LocationVocabulary.deliveryQuietLine)
        )
    }

    func testNotYetDecidedAsksInsteadOfOpeningSettings() {
        // ios has no location row for an app that has never asked, so this control must ask.
        XCTAssertEqual(LocationDetailPresentation.faultActionTitle(.requestPermission), LocationVocabulary.turnOnLocation)
        XCTAssertEqual(LocationDetailPresentation.faultActionTitle(.openSettings), LocationVocabulary.openSettingsAction)
        XCTAssertEqual(LocationDetailPresentation.faultActionTitle(.matchToAllowed), LocationVocabulary.matchToAllowedAction)
    }

    func testRecoveryButtonLabelsUseLocationVocabulary() {
        XCTAssertEqual(
            LocationDetailPresentation.recoveryButtonLabel(for: .openSettings),
            LocationVocabulary.openSettingsAction
        )
        XCTAssertEqual(
            LocationDetailPresentation.recoveryButtonLabel(for: .matchToAllowed(suggestedTier: .light)),
            LocationVocabulary.matchToAllowedAction
        )
    }

    func testTierFramingUsesLocationVocabulary() {
        XCTAssertEqual(LocationDetailPresentation.tierFraming, LocationVocabulary.tierChangeFraming)
    }

    @MainActor
    func testRecoveryActionsPerCapability() async {
        let softDowngrade = self.makeManager(capability: .whenInUse(accuracy: .full))
        await softDowngrade.start(tier: .balanced)
        XCTAssertEqual(softDowngrade.recoveryActions, [
            .openSettings,
            .matchToAllowed(suggestedTier: .light),
        ])

        let denied = self.makeManager(capability: .denied)
        await denied.start(tier: .balanced)
        XCTAssertEqual(denied.recoveryActions, [.openSettings])

        let servicesDisabled = self.makeManager(capability: .servicesDisabled)
        await servicesDisabled.start(tier: .balanced)
        XCTAssertEqual(servicesDisabled.recoveryActions, [.openSettings])

        let restricted = self.makeManager(capability: .restricted)
        await restricted.start(tier: .balanced)
        XCTAssertEqual(restricted.recoveryActions, [])
    }

    @MainActor
    func testMatchToAllowedUpdatesTier() async {
        let manager = self.makeManager(capability: .whenInUse(accuracy: .full))
        await manager.start(tier: .balanced)

        await manager.matchToAllowed()

        XCTAssertEqual(manager.tier, .light)
        XCTAssertEqual(manager.sourceState, .active)
    }

    func testPauseControlHidesForUnenrolledStatesIncludingInitialFaults() {
        XCTAssertFalse(locationShowsPauseControl(state: .readyToSetUp, isEnabled: false))
        XCTAssertFalse(locationShowsPauseControl(state: .needsAttention, isEnabled: false))
        XCTAssertFalse(locationShowsPauseControl(state: .off, isEnabled: false))
        XCTAssertFalse(locationShowsPauseControl(state: .off, isEnabled: true))
        XCTAssertFalse(locationShowsPauseControl(state: .enrolling, isEnabled: false))
        XCTAssertFalse(locationShowsPauseControl(state: .checking, isEnabled: false))

        XCTAssertTrue(locationShowsPauseControl(state: .active, isEnabled: true))
        XCTAssertTrue(locationShowsPauseControl(state: .active, isEnabled: false))
        XCTAssertTrue(locationShowsPauseControl(state: .paused, isEnabled: true))
        XCTAssertTrue(locationShowsPauseControl(state: .needsAttention, isEnabled: true))
    }

    func testRecoveryActionsForGrantBelowTierIncludeBothOpenSettingsAndMatchToAllowed() {
        XCTAssertEqual(locationRecoveryActions(for: .locationGrantBelowTier), [.openSettings, .matchToAllowed])
        XCTAssertEqual(locationRecoveryActions(for: .locationDenied), [.openSettings])
        XCTAssertEqual(locationRecoveryActions(for: .locationNotDetermined), [.requestPermission])
        XCTAssertEqual(locationRecoveryActions(for: .locationRestricted), [])
        XCTAssertEqual(locationRecoveryActions(for: nil), [])
    }

    @MainActor
    private func makeManager(capability: LocationCapability) -> LocationManager {
        let provider = MockLocationProvider()
        provider.capability = capability
        let clock = MockObserverClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocationDetailPresentationTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("MobileSegment", isDirectory: true)
        let uploader = MobileSegmentUploader(store: MobileSegmentStore(rootURL: root), clock: clock)
        return LocationManager(
            provider: provider,
            mobileSegmentEngine: MobileSegmentEngine(uploader: uploader, clock: clock),
            clock: clock,
            defaults: nil
        )
    }
}
