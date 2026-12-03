// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import LocalAuthentication
import UIKit
import XCTest
@testable import solstone_swift

@MainActor
final class DashboardAdmissionTests: XCTestCase {
    func testPreferenceChangesOnlyAfterVerificationAndIsExcludedFromBackup() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var allow = false
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in allow }
        XCTAssertFalse(pref.enabled)
        await pref.setEnabled(true)
        XCTAssertFalse(pref.enabled)
        allow = true
        await pref.setEnabled(true)
        XCTAssertTrue(pref.enabled)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertTrue(DashboardLockPreference(directory: directory).enabled)
        allow = false
        await pref.setEnabled(false)
        XCTAssertTrue(pref.enabled)
        allow = true
        await pref.setEnabled(false)
        XCTAssertFalse(DashboardLockPreference(directory: directory).enabled)
    }

    func testEachViewGetsFreshVerificationAndUsesPolicyInterval() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var contexts: [LAContext] = []
        let pref = DashboardLockPreference(directory: directory, capability: { (true, "Face ID") }) { context in
            XCTAssertEqual(context.touchIDAuthenticationAllowableReuseDuration, 0)
            XCTAssertFalse(contexts.contains { $0 === context })
            contexts.append(context)
            return true
        }
        await pref.setEnabled(true)
        let first = DashboardAdmission(preference: pref)
        let second = DashboardAdmission(preference: pref)
        await first.unlock()
        XCTAssertTrue(first.admitted)
        XCTAssertTrue(second.covered)
        let start = Date()
        first.interval = 60
        first.away(at: start)
        first.returned(at: start.addingTimeInterval(59))
        XCTAssertTrue(first.admitted)
        first.away(at: start)
        first.returned(at: start.addingTimeInterval(60))
        XCTAssertTrue(first.covered)
        await first.unlock()
        first.deviceLocked()
        XCTAssertTrue(first.covered)
        await first.unlock()
        first.interval = 0
        first.away(at: start)
        XCTAssertTrue(first.covered)
        XCTAssertEqual(contexts.count, 4)
    }

    func testScreenLockInvalidatesAnOutstandingPrompt() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var duringPrompt: (() -> Void)?
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in
            duringPrompt?()
            return true
        }
        await pref.setEnabled(true)
        let view = DashboardAdmission(preference: pref)
        duringPrompt = { view.deviceLocked() }
        await view.unlock()
        XCTAssertTrue(view.covered)
        XCTAssertFalse(view.prompting)
        duringPrompt = nil
        await view.unlock()
        XCTAssertTrue(view.admitted)
    }

    func testUnconfiguredDeviceKeepsTheJournalPINAvailable() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = true
        var verifyCalls = 0
        let pref = DashboardLockPreference(directory: directory, capability: { (configured, nil) }) { _ in
            verifyCalls += 1
            return true
        }
        let enabledOk = await pref.setEnabled(true)
        XCTAssertTrue(enabledOk)
        XCTAssertEqual(verifyCalls, 1)
        // Re-enabling when already enabled is a no-op and returns false.
        let duplicate = await pref.setEnabled(true)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(verifyCalls, 1)

        configured = false
        pref.refresh()
        let view = DashboardAdmission(preference: pref)
        XCTAssertFalse(view.covered)
        XCTAssertFalse(view.admitted)
        XCTAssertTrue(pref.enabled)
        XCTAssertFalse(SolstoneSceneDelegate.shouldCoverSnapshot(for: pref))

        // If passcode came back before disableWithoutPasscode, live refresh refuses without verify.
        configured = true
        XCTAssertFalse(pref.disableWithoutPasscode())
        XCTAssertTrue(pref.enabled)
        XCTAssertTrue(pref.hasPasscode)
        XCTAssertTrue(SolstoneSceneDelegate.shouldCoverSnapshot(for: pref))
        XCTAssertEqual(verifyCalls, 1)

        // When passcode is genuinely absent, disableWithoutPasscode removes the marker on disk without verify.
        configured = false
        pref.refresh()
        let revBefore = pref.revision
        XCTAssertTrue(pref.disableWithoutPasscode())
        XCTAssertFalse(pref.enabled)
        XCTAssertEqual(pref.revision, revBefore + 1)
        XCTAssertEqual(verifyCalls, 1)
        XCTAssertFalse(DashboardLockPreference(directory: directory).enabled)
    }

    func testEnablingFromJournalSettingsSheetAdmitsOnceEvenAtZeroInterval() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var allow = true
        var onVerifyStart: (() -> Void)?
        let pref = DashboardLockPreference(directory: directory, capability: { (true, "Face ID") }) { _ in
            onVerifyStart?()
            return allow
        }
        let view = DashboardAdmission(preference: pref)
        let otherView = DashboardAdmission(preference: pref)
        view.applyPolicy(pinEnabled: true, timeoutSeconds: 0)
        // Simulate system Face ID sheet making the scene .inactive while preference.changing is true.
        onVerifyStart = { view.handleScenePhase(.inactive) }
        let changed = await pref.setEnabled(true)
        XCTAssertTrue(changed)
        view.admitAfterEnable()
        view.handleRevisionChange(pref.revision)
        otherView.handleRevisionChange(pref.revision)
        XCTAssertTrue(view.admitted)
        XCTAssertFalse(view.covered)
        XCTAssertTrue(otherView.covered)

        // Ordinary .inactive when not prompting/changing still revokes at interval == 0.
        view.handleScenePhase(.inactive)
        XCTAssertTrue(view.covered)
        XCTAssertFalse(view.admitted)

        // .background always revokes even if a preference change is in progress.
        await view.unlock()
        XCTAssertTrue(view.admitted)
        view.handleScenePhase(.background)
        XCTAssertTrue(view.covered)

        // Failed verification returns false and does not admit.
        allow = false
        let failed = await pref.setEnabled(false)
        XCTAssertFalse(failed)
        XCTAssertTrue(pref.enabled)
    }

    func testLostPasscodeHoldsPinJournalOnlyUntilHandoffAckAndDropsNoPinImmediately() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = true
        let pref = DashboardLockPreference(directory: directory, capability: { (configured, nil) }) { _ in true }
        await pref.setEnabled(true)

        var screenLocks = 0
        let pinView = DashboardAdmission(preference: pref)
        pinView.screenLocked = { screenLocks += 1 }
        pinView.applyPolicy(pinEnabled: true, timeoutSeconds: 60)
        await pinView.unlock()
        XCTAssertFalse(pinView.covered)

        configured = false
        pinView.handleScenePhase(.active)
        XCTAssertTrue(pinView.covered)
        XCTAssertTrue(pinView.pinHandoffPending)
        XCTAssertEqual(screenLocks, 1)
        pinView.pinHandoffAcknowledged()
        XCTAssertFalse(pinView.covered)
        XCTAssertFalse(pinView.pinHandoffPending)

        // Restoring passcode re-covers cleanly.
        configured = true
        pinView.handleScenePhase(.active)
        XCTAssertTrue(pinView.covered)
        XCTAssertFalse(pinView.admitted)

        // No-PIN journal drops cover immediately with zero screenLocks.
        let noPinView = DashboardAdmission(preference: pref)
        var noPinScreenLocks = 0
        noPinView.screenLocked = { noPinScreenLocks += 1 }
        noPinView.applyPolicy(pinEnabled: false, timeoutSeconds: 300)
        await noPinView.unlock()
        configured = false
        noPinView.handleScenePhase(.active)
        XCTAssertFalse(noPinView.covered)
        XCTAssertEqual(noPinScreenLocks, 0)
    }

    func testSwitcherCoverKeepsTheExistingSceneWindowAndContent() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let surface = UIWindow(windowScene: scene)
        let root = UIViewController()
        surface.rootViewController = root
        surface.isHidden = false
        defer { surface.isHidden = true }
        let delegate = SolstoneSceneDelegate()
        delegate.shouldCoverSnapshot = { true }
        let originalSubviews = surface.subviews
        delegate.sceneWillResignActive(scene)
        let cover = try XCTUnwrap(surface.subviews.last)
        XCTAssertEqual(cover.backgroundColor, .systemBackground)
        XCTAssertEqual(cover.frame, surface.bounds)
        XCTAssertFalse(originalSubviews.contains(cover))
        delegate.sceneDidBecomeActive(scene)
        XCTAssertEqual(surface.subviews, originalSubviews)
        XCTAssertTrue(surface.rootViewController === root)
    }

    func testJournalPinCoversTheSnapshotOnlyInTheBackground() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        XCTAssertFalse(pref.enabled)
        let view = DashboardAdmission(preference: pref)
        view.applyPolicy(pinEnabled: true, timeoutSeconds: 60)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let surface = UIWindow(windowScene: scene)
        surface.rootViewController = UIViewController()
        surface.isHidden = false
        defer { surface.isHidden = true }
        let delegate = SolstoneSceneDelegate()
        delegate.shouldCoverSnapshot = { SolstoneSceneDelegate.shouldCoverSnapshot(for: pref) }
        delegate.shouldCoverBackgroundSnapshot = { SolstoneSceneDelegate.shouldCoverBackgroundSnapshot(for: pref) }
        let originalSubviews = surface.subviews

        delegate.sceneWillResignActive(scene)
        XCTAssertEqual(surface.subviews, originalSubviews)
        delegate.sceneDidEnterBackground(scene)
        let cover = try XCTUnwrap(surface.subviews.last)
        XCTAssertFalse(originalSubviews.contains(cover))
        XCTAssertEqual(cover.backgroundColor, .systemBackground)
        delegate.sceneDidBecomeActive(scene)
        XCTAssertEqual(surface.subviews, originalSubviews)

        view.applyPolicy(pinEnabled: false, timeoutSeconds: 300)
        delegate.sceneWillResignActive(scene)
        delegate.sceneDidEnterBackground(scene)
        XCTAssertEqual(surface.subviews, originalSubviews)
        delegate.sceneDidBecomeActive(scene)
    }

    func testBuiltFaceIDPurposeIsPresent() {
        XCTAssertEqual(Bundle(for: AppDelegate.self).object(forInfoDictionaryKey: "NSFaceIDUsageDescription") as? String,
                       AppStrings.ios_dashboard_permission())
    }
}
