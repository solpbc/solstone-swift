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
        let pref = DashboardLockPreference(directory: directory, capability: { (configured, nil) }) { _ in true }
        await pref.setEnabled(true)
        configured = false
        pref.refresh()
        let view = DashboardAdmission(preference: pref)
        XCTAssertFalse(view.covered)
        XCTAssertFalse(view.admitted)
        XCTAssertTrue(pref.enabled)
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

    func testBuiltFaceIDPurposeIsPresent() {
        XCTAssertEqual(Bundle(for: AppDelegate.self).object(forInfoDictionaryKey: "NSFaceIDUsageDescription") as? String,
                       AppStrings.ios_dashboard_permission())
    }
}
