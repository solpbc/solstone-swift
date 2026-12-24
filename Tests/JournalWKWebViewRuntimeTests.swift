// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import Network
import os
import SolstoneSPL
import SwiftUI
import WebKit
import XCTest

/// Runtime coverage for the production shape: loopback HTTP, a server redirect,
/// an external boot script, and an API fetch. State-machine tests cannot prove
/// that WebKit and its delegate actually carry this sequence end to end.
@MainActor
final class JournalWKWebViewRuntimeTests: XCTestCase {
    /// WebKit derives `performance.timeOrigin` from the current clocks on every read and rounds it to
    /// 1 ms, so two reads of one document can differ by 1. A reload moves it by far more than this.
    private static let timeOriginTolerance = 2.0

    func testOpenPaneRestoresDocumentAddressAfterTunnelReconnect() async throws {
        let address = "/app/recovered/?q=a%26b#part%2F2"
        let first = try LoopbackJournalFixture(reportDocument: true, pushAddress: address)
        let firstPort = try await first.start()
        defer { first.stop() }
        let second = try LoopbackJournalFixture(reportDocument: true)
        let secondPort = try await second.start()
        defer { second.stop() }

        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
        appConfig.seedUITestPairing(deviceID: "journal-reconnect-test")
        XCTAssertTrue(appConfig.journalSendConfirmed)

        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        tunnel.forceConnected(port: Int(firstPort), via: .lan)
        let log = DiagnosticLog()
        let pane = InAppJournalView(presentation: .detail)
            .environment(appConfig)
            .environment(tunnel)
            .environment(PairFlowRouter())
            .environment(log)
            .environment(ConnectionSyncModel(clock: SystemObserverClock()) {
                ConnectionSyncInputs(
                    tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                    confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
                )
            })
            .environment(ConnectionStallMonitor(
                store: InMemoryConnectionStallStore(),
                clock: SystemConnectionStallClock(),
                credentials: credentials
            ))
        let controller = UIHostingController(rootView: pane)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let previous = try await self.waitForDocumentReport(from: first)
        XCTAssertEqual(previous.address, address)
        XCTAssertEqual(previous.title, "journal-ready")

        tunnel.forceDisconnectedForUITest()
        XCTAssertNil(tunnel.activeConnection)

        tunnel.forceConnected(port: Int(secondPort), via: .lan)
        let current = try await self.waitForDocumentReport(from: second)
        XCTAssertTrue(log.events.contains { $0.message == "teardown" })
        XCTAssertEqual(current.address, address)
        XCTAssertEqual(current.title, "journal-recovered")
        XCTAssertGreaterThan(current.timeOrigin, previous.timeOrigin)
    }

    func testOpenPanePreservesDocumentAndSessionStorageAcrossSamePortReconnect() async throws {
        let address = "/app/thinking/#byo-setup"
        let fixture = try LoopbackJournalFixture(reportDocument: true, pushAddress: address)
        let port = try await fixture.start()
        defer { fixture.stop() }

        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
        appConfig.seedUITestPairing(deviceID: "journal-same-port-reconnect-test")

        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        tunnel.forceConnected(port: Int(port), via: .lan)
        let log = DiagnosticLog()
        let pane = InAppJournalView(presentation: .detail)
            .environment(appConfig)
            .environment(tunnel)
            .environment(PairFlowRouter())
            .environment(log)
            .environment(ConnectionSyncModel(clock: SystemObserverClock()) {
                ConnectionSyncInputs(
                    tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                    confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
                )
            })
            .environment(ConnectionStallMonitor(
                store: InMemoryConnectionStallStore(),
                clock: SystemConnectionStallClock(),
                credentials: credentials
            ))
        let controller = UIHostingController(rootView: pane)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 820, height: 1180))
        }
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 1180)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let initial = try await self.waitForDocumentReport(from: fixture)
        XCTAssertEqual(initial.address, address)
        XCTAssertEqual(initial.title, "journal-ready")

        let originalWebView = try XCTUnwrap(
            Self.findWKWebView(in: controller.view) ?? Self.findWKWebView(in: window)
        )
        _ = try await originalWebView.evaluateJavaScript("window.sessionStorage.setItem('oauth_pending', 'keep-me')")

        tunnel.forceDisconnectedForUITest()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(tunnel.activeConnection)

        tunnel.forceConnected(port: Int(port), via: .lan)
        try await Task.sleep(for: .milliseconds(100))

        let currentWebView = try XCTUnwrap(
            Self.findWKWebView(in: controller.view) ?? Self.findWKWebView(in: window)
        )
        XCTAssertTrue(currentWebView === originalWebView, "same-port reconnect must keep the existing WKWebView mounted")
        XCTAssertFalse(log.events.contains { $0.message == "teardown" })
        XCTAssertEqual(fixture.requestedPaths.filter { $0 == "/" }.count, 1)
        let stored = try await currentWebView.evaluateJavaScript("window.sessionStorage.getItem('oauth_pending')") as? String
        XCTAssertEqual(stored, "keep-me")
        let timeOrigin = try await currentWebView.evaluateJavaScript("performance.timeOrigin") as? Double
        XCTAssertEqual(timeOrigin ?? -1, initial.timeOrigin, accuracy: Self.timeOriginTolerance)
    }

    func testLoadedPaneStaysVisibleAndInteractiveAcrossBriefReconnectWithNegativeTwins() async throws {
        let address = "/app/thinking/#byo-setup"
        let fixture = try LoopbackJournalFixture(reportDocument: true, pushAddress: address)
        let port = try await fixture.start()
        defer { fixture.stop() }

        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
        appConfig.seedUITestPairing(deviceID: "journal-brief-reconnect-visibility-test")

        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        tunnel.forceConnected(port: Int(port), via: .lan)
        let log = DiagnosticLog()
        let syncModel = ConnectionSyncModel(clock: SystemObserverClock()) {
            ConnectionSyncInputs(
                tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
            )
        }
        let pane = InAppJournalView(presentation: .detail)
            .environment(appConfig)
            .environment(tunnel)
            .environment(PairFlowRouter())
            .environment(log)
            .environment(syncModel)
            .environment(ConnectionStallMonitor(
                store: InMemoryConnectionStallStore(),
                clock: SystemConnectionStallClock(),
                credentials: credentials
            ))
        let controller = UIHostingController(rootView: pane)
        let window = Self.makeHostWindow(for: controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let initial = try await self.waitForDocumentReport(from: fixture)
        XCTAssertEqual(initial.address, address)
        let originalWebView = try XCTUnwrap(
            Self.findWKWebView(in: controller.view) ?? Self.findWKWebView(in: window)
        )
        _ = try await originalWebView.evaluateJavaScript("window.sessionStorage.setItem('pairing_code', 'A85BF5BM')")

        // Transient reconnect: tunnel drops into .connecting (as on returning from Safari).
        tunnel.state = .connecting
        syncModel.refreshNow()
        XCTAssertNil(tunnel.activeConnection)
        XCTAssertEqual(syncModel.status, .connecting)
        try await self.waitUntil {
            window.layoutIfNeeded()
            return Self.hitTestResolvesInto(originalWebView, in: window)
                && Self.isAccessibleInHierarchy(originalWebView, root: controller.view)
        }
        XCTAssertTrue(
            Self.hitTestResolvesInto(originalWebView, in: window),
            "loaded WKWebView must remain uncovered and interactive during transient reconnect"
        )
        XCTAssertTrue(
            Self.isAccessibleInHierarchy(originalWebView, root: controller.view),
            "loaded WKWebView must remain accessible during transient reconnect"
        )

        // Negative twin 1: sustained offline state must cover the loaded WebView behind waitingView.
        tunnel.forceDisconnectedForUITest()
        syncModel.refreshNow()
        XCTAssertEqual(syncModel.status, .offline)
        try await self.waitUntil {
            window.layoutIfNeeded()
            return !Self.hitTestResolvesInto(originalWebView, in: window)
        }
        XCTAssertFalse(
            Self.hitTestResolvesInto(originalWebView, in: window),
            "sustained offline must cover the mounted WebView behind the waiting overlay"
        )
        XCTAssertFalse(
            Self.isAccessibleInHierarchy(originalWebView, root: controller.view),
            "the page could be read out behind the waiting card"
        )

        // Returning to transient .connecting and reconnecting on the same port keeps the exact DOM.
        tunnel.state = .connecting
        syncModel.refreshNow()
        tunnel.forceConnected(port: Int(port), via: .lan)
        syncModel.refreshNow()
        try await self.waitUntil {
            window.layoutIfNeeded()
            return Self.hitTestResolvesInto(originalWebView, in: window)
        }
        let currentWebView = try XCTUnwrap(
            Self.findWKWebView(in: controller.view) ?? Self.findWKWebView(in: window)
        )
        XCTAssertTrue(currentWebView === originalWebView)
        XCTAssertTrue(
            Self.isAccessibleInHierarchy(originalWebView, root: controller.view),
            "the page stayed hidden from assistive tech after the connection returned"
        )
        XCTAssertEqual(fixture.requestedPaths.filter { $0 == "/" }.count, 1)
        let code = try await currentWebView.evaluateJavaScript("window.sessionStorage.getItem('pairing_code')") as? String
        XCTAssertEqual(code, "A85BF5BM")
        let timeOrigin = try await currentWebView.evaluateJavaScript("performance.timeOrigin") as? Double
        XCTAssertEqual(timeOrigin ?? -1, initial.timeOrigin, accuracy: Self.timeOriginTolerance)

        // Negative twin 2: terminal pairing refusal must end the page. This pane has a keeper of its own.
        tunnel.state = .error(.refusalsExhausted)
        syncModel.refreshNow()
        try await self.waitUntil {
            window.layoutIfNeeded()
            return Self.findWKWebView(in: window) == nil
        }
        XCTAssertNil(Self.findWKWebView(in: window), "the page is still there behind the pair again card")
        XCTAssertNil(originalWebView.navigationDelegate)
        XCTAssertEqual(fixture.requestedPaths.filter { $0 == "/" }.count, 1)

        // Negative twin 3: cold-opening a fresh pane while disconnected must show waitingView.
        let coldTunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        coldTunnel.state = .connecting
        let coldSync = ConnectionSyncModel(clock: SystemObserverClock()) {
            ConnectionSyncInputs(
                tunnelState: coldTunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
            )
        }
        let coldPane = InAppJournalView(presentation: .detail)
            .environment(appConfig)
            .environment(coldTunnel)
            .environment(PairFlowRouter())
            .environment(DiagnosticLog())
            .environment(coldSync)
            .environment(ConnectionStallMonitor(
                store: InMemoryConnectionStallStore(),
                clock: SystemConnectionStallClock(),
                credentials: credentials
            ))
        let coldController = UIHostingController(rootView: coldPane)
        let coldWindow = Self.makeHostWindow(for: coldController)
        defer {
            coldWindow.isHidden = true
            coldWindow.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(100))
        coldWindow.layoutIfNeeded()
        XCTAssertNil(Self.findWKWebView(in: coldController.view), "cold disconnected pane must not mount an uncovered WebView")
    }

    func testProcessTerminationWhileDisconnectedShowsWaitingAndReloadsCurrentPageOnReconnect() async throws {
        let address = "/app/recovered/?tab=notes#byo-setup"
        let fixture = try LoopbackJournalFixture(reportDocument: true, pushAddress: address)
        let port = try await fixture.start()
        defer { fixture.stop() }

        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
        appConfig.seedUITestPairing(deviceID: "journal-termination-reconnect-test")

        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        tunnel.forceConnected(port: Int(port), via: .lan)
        let log = DiagnosticLog()
        let syncModel = ConnectionSyncModel(clock: SystemObserverClock()) {
            ConnectionSyncInputs(
                tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
            )
        }
        let pane = InAppJournalView(presentation: .detail)
            .environment(appConfig)
            .environment(tunnel)
            .environment(PairFlowRouter())
            .environment(log)
            .environment(syncModel)
            .environment(ConnectionStallMonitor(
                store: InMemoryConnectionStallStore(),
                clock: SystemConnectionStallClock(),
                credentials: credentials
            ))
        let controller = UIHostingController(rootView: pane)
        let window = Self.makeHostWindow(for: controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let initial = try await self.waitForDocumentReport(from: fixture)
        XCTAssertEqual(initial.address, address)
        XCTAssertEqual(initial.title, "journal-ready")
        let originalWebView = try XCTUnwrap(
            Self.findWKWebView(in: controller.view) ?? Self.findWKWebView(in: window)
        )

        // Brief disconnect keeps the loaded page visible, then WebKit kills the content process.
        tunnel.state = .connecting
        syncModel.refreshNow()
        try await self.waitUntil {
            window.layoutIfNeeded()
            return Self.hitTestResolvesInto(originalWebView, in: window)
        }

        originalWebView.navigationDelegate?.webViewWebContentProcessDidTerminate?(originalWebView)
        try await self.waitUntil {
            window.layoutIfNeeded()
            return !Self.hitTestResolvesInto(originalWebView, in: window)
        }
        XCTAssertFalse(
            Self.hitTestResolvesInto(originalWebView, in: window),
            "process termination while disconnected must cover the dead WebView behind waitingView"
        )

        // Same-port reconnect retries automatically and reloads the committed same-origin address.
        tunnel.forceConnected(port: Int(port), via: .lan)
        syncModel.refreshNow()
        try await self.waitUntil(timeout: .seconds(10)) {
            fixture.documentReport?.title == "journal-recovered"
        }
        let recovered = try XCTUnwrap(fixture.documentReport)
        XCTAssertEqual(recovered.address, address)
        XCTAssertEqual(recovered.title, "journal-recovered")
        XCTAssertTrue(fixture.requestedPaths.contains("/app/recovered/"))

        // Unconfirming mark still tears down the mounted WebView cleanly.
        appConfig.journalSendConfirmed = false
        try await self.waitUntil {
            window.layoutIfNeeded()
            return Self.findWKWebView(in: controller.view) == nil
        }
        XCTAssertTrue(log.events.contains { $0.message == "teardown" })
    }

    func testOpenPaneRecoversWhenSamePortReturnsAfterTransientLoadFailure() async throws {
        let probe = try LoopbackJournalFixture()
        let port = try await probe.start()
        probe.stop()
        try await Task.sleep(for: .milliseconds(100))

        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
        appConfig.seedUITestPairing(deviceID: "journal-same-port-recovery-test")

        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        tunnel.forceConnected(port: Int(port), via: .lan)
        let log = DiagnosticLog()
        let pane = InAppJournalView(presentation: .detail)
            .environment(appConfig)
            .environment(tunnel)
            .environment(PairFlowRouter())
            .environment(log)
            .environment(ConnectionSyncModel(clock: SystemObserverClock()) {
                ConnectionSyncInputs(
                    tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                    confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
                )
            })
            .environment(ConnectionStallMonitor(
                store: InMemoryConnectionStallStore(),
                clock: SystemConnectionStallClock(),
                credentials: credentials
            ))
        let controller = UIHostingController(rootView: pane)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 820, height: 1180))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let failureDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !log.events.contains(where: { $0.message == "failure" }) && ContinuousClock.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(log.events.contains { $0.message == "failure" }, "initial load should fail against closed port")

        tunnel.forceDisconnectedForUITest()
        try await Task.sleep(for: .milliseconds(100))

        let recovered = try LoopbackJournalFixture(
            reportDocument: true,
            port: try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        )
        let reboundPort = try await recovered.start()
        defer { recovered.stop() }
        XCTAssertEqual(reboundPort, port)

        tunnel.forceConnected(port: Int(port), via: .lan)
        let report = try await self.waitForDocumentReport(from: recovered)
        XCTAssertEqual(report.title, "journal-ready")
    }

    private static func makeHostWindow(for controller: UIViewController) -> UIWindow {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 820, height: 1180))
        }
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 1180)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        window.layoutIfNeeded()
        return window
    }

    private static func hitTestResolvesInto(_ webView: WKWebView, in window: UIWindow) -> Bool {
        let center = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        guard let hit = window.hitTest(center, with: nil) else { return false }
        return hit.isDescendant(of: webView)
    }

    private static func isAccessibleInHierarchy(_ view: UIView, root: UIView) -> Bool {
        var cursor: UIView? = view
        while let current = cursor {
            if current.accessibilityElementsHidden { return false }
            if current === root { break }
            cursor = current.superview
        }
        return true
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func findWKWebView(in view: UIView) -> WKWebView? {
        if let webView = view as? WKWebView {
            return webView
        }
        for subview in view.subviews {
            if let found = Self.findWKWebView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func waitForDocumentReport(from fixture: LoopbackJournalFixture) async throws -> LoopbackJournalFixture.DocumentReport {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if let report = fixture.documentReport { return report }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(fixture.documentReport, "Journal did not report its document")
    }

    func testLoopbackRedirectAndBootGraphReachReadyDocument() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }

        let log = DiagnosticLog()
        var states: [JournalWebPresentation.LoadState] = []
        let coordinator = JournalWebView.Coordinator(diagnosticLog: log) { state in
            states.append(state)
        }
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator
        await Self.makeOneOfTheApps(webView, port: port)
        defer {
            coordinator.teardown()
            webView.stopLoading()
            webView.navigationDelegate = nil
        }

        coordinator.requestLoad(
            url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/")),
            reloadToken: 0,
            webView: webView
        )

        let title = try await self.waitForDocumentTitle("journal-ready", in: webView)
        XCTAssertEqual(title, "journal-ready")
        XCTAssertEqual(states.last, .loaded)
        XCTAssertTrue(log.events.contains { $0.category == .journal && $0.message == "redirect" })
        XCTAssertTrue(log.events.contains { $0.category == .journal && $0.message == "commit" })
        XCTAssertTrue(log.events.contains { $0.category == .journal && $0.message == "finish" })
        XCTAssertTrue(
            Set(fixture.requestedPaths).isSuperset(
                of: Set(["/", "/app/home/", "/static/boot.js", "/api/pulse"])
            ),
            "requested paths: \(fixture.requestedPaths)"
        )
    }

    func testDeletedLoopbackCookieIsRestoredForSameOriginNavigation() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }

        let log = DiagnosticLog()
        var states: [JournalWebPresentation.LoadState] = []
        let coordinator = JournalWebView.Coordinator(diagnosticLog: log) { state in
            states.append(state)
        }
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator
        await Self.makeOneOfTheApps(webView, port: port)
        defer {
            coordinator.teardown()
            webView.stopLoading()
            webView.navigationDelegate = nil
        }

        coordinator.requestLoad(
            url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/")),
            reloadToken: 0,
            webView: webView
        )

        let title = try await self.waitForDocumentTitle("journal-ready", in: webView)
        XCTAssertEqual(title, "journal-ready")

        await self.deleteLoopbackCookies(from: webView)

        _ = try await webView.evaluateJavaScript("window.location = '/app/recovered/'")
        let recoveredTitle = try await self.waitForDocumentTitle("journal-recovered", in: webView)
        XCTAssertEqual(recoveredTitle, "journal-recovered")

        let recoveredAdmissions = fixture.admissionsSnapshot.filter { $0.path == "/app/recovered/" }
        XCTAssertEqual(recoveredAdmissions.count, 2)
        XCTAssertEqual(recoveredAdmissions.map(\.admitted), [false, true])
    }

    func testRecoveryOfSameURLDoesNotDedupAwayTheReload() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }

        let log = DiagnosticLog()
        var states: [JournalWebPresentation.LoadState] = []
        let coordinator = JournalWebView.Coordinator(diagnosticLog: log) { state in
            states.append(state)
        }
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator
        await Self.makeOneOfTheApps(webView, port: port)
        defer {
            coordinator.teardown()
            webView.stopLoading()
            webView.navigationDelegate = nil
        }

        let originalURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
        coordinator.requestLoad(
            url: originalURL,
            reloadToken: 0,
            webView: webView
        )

        let initialTitle = try await self.waitForDocumentTitle("journal-ready", in: webView)
        XCTAssertEqual(initialTitle, "journal-ready")

        await self.deleteLoopbackCookies(from: webView)

        _ = try await webView.evaluateJavaScript("window.location = '\(originalURL.absoluteString)'")

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        var completed = false
        while clock.now < deadline {
            let admissions = fixture.admissionsSnapshot
            if let refusalIndex = admissions.firstIndex(where: { $0.path == "/" && !$0.admitted }) {
                if admissions[refusalIndex...].contains(where: { $0.path == "/api/pulse" && $0.admitted }) {
                    completed = true
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(completed, "recovery document did not finish booting")

        let snapshot = fixture.admissionsSnapshot
        coordinator.requestLoad(url: originalURL, reloadToken: 0, webView: webView)

        let pollDeadline = clock.now.advanced(by: .seconds(1))
        while clock.now < pollDeadline {
            XCTAssertEqual(
                fixture.admissionsSnapshot.map { "\($0.path):\($0.admitted)" },
                snapshot.map { "\($0.path):\($0.admitted)" }
            )
            try await Task.sleep(for: .milliseconds(50))
        }

        let rootAdmissions = fixture.admissionsSnapshot.filter { $0.path == "/" }
        XCTAssertEqual(rootAdmissions.count, 3)
        XCTAssertEqual(rootAdmissions.filter { !$0.admitted }.count, 1)
        XCTAssertEqual(rootAdmissions.filter { $0.admitted }.count, 2)
    }

    func testRecoveryOfDifferentURLDoesNotReplaceLatestLoad() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }

        let log = DiagnosticLog()
        var states: [JournalWebPresentation.LoadState] = []
        let coordinator = JournalWebView.Coordinator(diagnosticLog: log) { state in
            states.append(state)
        }
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = coordinator
        await Self.makeOneOfTheApps(webView, port: port)
        defer {
            coordinator.teardown()
            webView.stopLoading()
            webView.navigationDelegate = nil
        }

        let originalURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
        coordinator.requestLoad(
            url: originalURL,
            reloadToken: 0,
            webView: webView
        )

        let initialTitle = try await self.waitForDocumentTitle("journal-ready", in: webView)
        XCTAssertEqual(initialTitle, "journal-ready")

        await self.deleteLoopbackCookies(from: webView)

        _ = try await webView.evaluateJavaScript("window.location = '/app/recovered/'")
        let recoveredTitle = try await self.waitForDocumentTitle("journal-recovered", in: webView)
        XCTAssertEqual(recoveredTitle, "journal-recovered")

        let recoveredAdmissions = fixture.admissionsSnapshot.filter { $0.path == "/app/recovered/" }
        XCTAssertEqual(recoveredAdmissions.count, 2)
        XCTAssertEqual(recoveredAdmissions.map(\.admitted), [false, true])

        let snapshot = fixture.admissionsSnapshot
        coordinator.requestLoad(url: originalURL, reloadToken: 0, webView: webView)

        let clock = ContinuousClock()
        let pollDeadline = clock.now.advanced(by: .seconds(1))
        while clock.now < pollDeadline {
            XCTAssertEqual(
                fixture.admissionsSnapshot.map { "\($0.path):\($0.admitted)" },
                snapshot.map { "\($0.path):\($0.admitted)" }
            )
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// What `JournalWebView` does for every page it makes, so the app opens it and blocks it with the others.
    private static func makeOneOfTheApps(_ webView: WKWebView, port: UInt16) async {
        let fence = JournalPageFence.shared
        fence.add(webView, port: Int(port), handlers: .init())
        // An earlier test may have left pages blocked.
        await fence.open(port: Int(port))
    }

    private func deleteLoopbackCookies(from webView: WKWebView) async {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let cookies = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        for cookie in cookies where cookie.name == LoopbackCapability.cookieName {
            await withCheckedContinuation { continuation in
                store.delete(cookie) { continuation.resume() }
            }
        }
    }

    func testExternalLocationActivationsAreHandedOffWithoutLoadFailure() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }
        let recorder = RuntimeJournalRecorder()
        let journal = try await self.makeJournal(port: port, recorder: recorder)
        defer { journal.teardown() }

        _ = try await journal.webView.evaluateJavaScript("window.location = 'https://example.test/script'")
        try await self.waitForOpenCount(1, recorder: recorder)
        XCTAssertEqual(recorder.openedURLs, [try XCTUnwrap(URL(string: "https://example.test/script"))])

        _ = try await journal.webView.evaluateJavaScript(
            "setTimeout(function(){ window.location = 'https://example.test/delayed'; }, 0)"
        )
        try await self.waitForOpenCount(2, recorder: recorder)
        XCTAssertEqual(recorder.openedURLs[1], try XCTUnwrap(URL(string: "https://example.test/delayed")))

        let repeatedURL = try XCTUnwrap(URL(string: "https://example.test/repeat"))
        _ = try await journal.webView.evaluateJavaScript(
            "window.location = 'https://example.test/repeat'; " +
                "setTimeout(function(){ window.location = 'https://example.test/repeat'; }, 150)"
        )
        try await self.waitForOpenCount(4, recorder: recorder)
        XCTAssertEqual(Array(recorder.openedURLs.suffix(2)), [repeatedURL, repeatedURL])

        let title = try await self.waitForDocumentTitle("journal-ready", in: journal.webView)
        XCTAssertEqual(title, "journal-ready")
        XCTAssertFalse(recorder.states.contains { state in
            if case .error(message: JournalWebPresentation.loadFailureMessage) = state { return true }
            return false
        })
    }

    func testRedirectToExternalAuthorityOpensWithoutCommittingForeignURL() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }
        let recorder = RuntimeJournalRecorder()
        let journal = try await self.makeJournal(port: port, recorder: recorder)
        defer { journal.teardown() }
        let foreignURL = try XCTUnwrap(URL(string: "https://example.test/foreign"))

        _ = try await journal.webView.evaluateJavaScript("window.location = '/redirect-foreign'")
        try await self.waitForOpenCount(1, recorder: recorder)
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(recorder.openedURLs, [foreignURL])
        XCTAssertNotEqual(journal.webView.url, foreignURL)
        let title = try await self.waitForDocumentTitle("journal-ready", in: journal.webView)
        XCTAssertEqual(title, "journal-ready")
        XCTAssertFalse(fixture.requestedPaths.contains("/foreign"))
    }

    func testBlankTargetAndWindowOpenHandoffAndSameAuthorityLoad() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }
        let recorder = RuntimeJournalRecorder()
        let journal = try await self.makeJournal(
            port: port,
            recorder: recorder,
            allowsJavaScriptWindows: true
        )
        defer { journal.teardown() }

        _ = try await journal.webView.evaluateJavaScript("document.getElementById('blank').click()")
        try await self.waitForOpenCount(1, recorder: recorder)
        XCTAssertEqual(recorder.openedURLs, [try XCTUnwrap(URL(string: "https://example.test/blank"))])

        _ = try await journal.webView.evaluateJavaScript("document.getElementById('blank').click()")
        try await self.waitForOpenCount(2, recorder: recorder)
        XCTAssertEqual(recorder.openedURLs.count, 2)

        _ = try await journal.webView.evaluateJavaScript("window.open('https://example.test/open')")
        try await self.waitForOpenCount(3, recorder: recorder)
        XCTAssertEqual(recorder.openedURLs[2], try XCTUnwrap(URL(string: "https://example.test/open")))

        _ = try await journal.webView.evaluateJavaScript("document.getElementById('same').click()")
        let title = try await self.waitForDocumentTitle("same-authority-target", in: journal.webView)
        XCTAssertEqual(title, "same-authority-target")
        XCTAssertEqual(recorder.openedURLs.count, 3)
    }

    /// A tap just before the journal was closed can come through afterwards.
    func testAPageThatIsPutAwayOpensNoLink() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }
        let recorder = RuntimeJournalRecorder()
        let journal = try await self.makeJournal(port: port, recorder: recorder, allowsJavaScriptWindows: true)
        defer { journal.teardown() }
        let host = try XCTUnwrap(JournalImportHost(entryURL: try XCTUnwrap(journal.webView.url), intake: nil))
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        host.continuity = continuity
        journal.coordinator.importHost = host

        continuity.show(as: .hidden)
        for link in [
            "document.getElementById('blank').click()", "window.open('https://example.test/open')",
            "location.href = 'https://example.test/here'",
        ] {
            _ = try await journal.webView.evaluateJavaScript("\(link); 0")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(recorder.openedURLs, [], link)
            recorder.openedURLs = []
        }

        continuity.show(as: .visible)
        _ = try await journal.webView.evaluateJavaScript("document.getElementById('blank').click()")
        try await self.waitForOpenCount(1, recorder: recorder)
        XCTAssertEqual(recorder.openedURLs, [try XCTUnwrap(URL(string: "https://example.test/blank"))])
    }

    func testConfirmAndPromptDrawAPanelAndAnswerWhatTheOwnerChose() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }
        let journal = try await self.makeJournal(port: port, recorder: RuntimeJournalRecorder())
        defer { journal.teardown() }
        let panels = journal.coordinator.panels

        let confirmed = Task { try await journal.webView.evaluateJavaScript("confirm('unpair this device?')") as? Bool }
        let confirmPanel = try await self.waitForOpenPanel(panels)
        XCTAssertEqual(confirmPanel.message, "unpair this device?")
        XCTAssertNotNil(confirmPanel.presentingViewController)
        XCTAssertEqual(confirmPanel.actions.map(\.title), ["cancel", "ok"])
        panels.answer(accepted: false)
        let declined = try await confirmed.value
        XCTAssertEqual(declined, false)

        let accepted = Task { try await journal.webView.evaluateJavaScript("confirm('unpair this device?')") as? Bool }
        _ = try await self.waitForOpenPanel(panels)
        panels.answer(accepted: true)
        let acceptedValue = try await accepted.value
        XCTAssertEqual(acceptedValue, true)

        let renamed = Task { try await journal.webView.evaluateJavaScript("prompt('rename this key', 'old name')") as? String }
        let promptPanel = try await self.waitForOpenPanel(panels)
        XCTAssertEqual(promptPanel.message, "rename this key")
        XCTAssertEqual(promptPanel.textFields?.first?.text, "old name")
        promptPanel.textFields?.first?.text = "laptop"
        panels.answer(accepted: true)
        let newName = try await renamed.value
        XCTAssertEqual(newName, "laptop")
    }

    func testAPanelOpenWhenThePaneClosesAnswersCancel() async throws {
        let fixture = try LoopbackJournalFixture()
        let port = try await fixture.start()
        defer { fixture.stop() }
        let journal = try await self.makeJournal(port: port, recorder: RuntimeJournalRecorder())
        defer { journal.teardown() }

        let confirmed = Task { try await journal.webView.evaluateJavaScript("confirm('unpair this device?')") as? Bool }
        _ = try await self.waitForOpenPanel(journal.coordinator.panels)
        journal.coordinator.teardown()
        let answer = try await confirmed.value
        XCTAssertEqual(answer, false)
        XCTAssertNil(journal.coordinator.panels.openAlert)
    }

    private func waitForOpenPanel(_ panels: JournalWebPanels) async throws -> UIAlertController {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            if let alert = panels.openAlert { return alert }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(panels.openAlert, "no panel opened")
    }

    private func makeJournal(
        port: UInt16,
        recorder: RuntimeJournalRecorder,
        allowsJavaScriptWindows: Bool = false
    ) async throws -> RuntimeJournal {
        let diagnosticLog = DiagnosticLog()
        let coordinator = JournalWebView.Coordinator(
            diagnosticLog: diagnosticLog,
            setState: { recorder.states.append($0) },
            opener: { url in
                recorder.openedURLs.append(url)
                return true
            }
        )
        let configuration = JournalWebHostContractConfiguration.make(diagnosticLog: diagnosticLog)
        if allowsJavaScriptWindows {
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        await Self.makeOneOfTheApps(webView, port: port)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        webView.frame = window.bounds
        root.view.addSubview(webView)
        window.makeKeyAndVisible()
        coordinator.observeForeground(of: webView)
        coordinator.requestLoad(
            url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/")),
            reloadToken: 0,
            webView: webView
        )
        _ = try await self.waitForDocumentTitle("journal-ready", in: webView)
        return RuntimeJournal(webView: webView, window: window, coordinator: coordinator)
    }

    private func waitForOpenCount(_ expected: Int, recorder: RuntimeJournalRecorder) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            if recorder.openedURLs.count >= expected { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("expected \(expected) external opens, got \(recorder.openedURLs.count)")
    }

    private func waitForDocumentTitle(_ expected: String, in webView: WKWebView) async throws -> String? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        var lastTitle: String?
        while clock.now < deadline {
            lastTitle = try await webView.evaluateJavaScript("document.title") as? String
            if lastTitle == expected {
                return lastTitle
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("document title did not become \(expected); last=\(lastTitle ?? "nil")")
        return lastTitle
    }

    func testMountedJournalLiveTilesAvailabilityThroughRealTilePinsAndOpener() async throws {
        let tileID = "tl_0123456789abcdef01234567"
        let indexHTML = Data("<!doctype html><title>probe</title><p>ok</p>".utf8)
        let manifestBytes = Data("manifest-\(tileID)".utf8)
        let indexCID = WebTileCID.encode(TilePackage.cidV1(indexHTML, codec: WebTileCID.raw))
        let manifestCID = WebTileCID.encode(TilePackage.cidV1(manifestBytes, codec: WebTileCID.dagCBOR))
        let packageBody = """
        {"tile_id":"\(tileID)","manifest_cid":"\(manifestCID)","name":"Probe Tile","resources":[{"path":"/","cid":"\(indexCID)","size":\(indexHTML.count),"content_type":"text/html; charset=utf-8"}]}
        """
        let openSessionBody = """
        {"session_id":"ts_0123456789abcdef","tile_id":"\(tileID)","manifest_cid":"\(manifestCID)","ready":{"proto":"solstone.journal.tile","v":1,"kind":"ready"}}
        """

        enum ServerMode: Sendable {
            case off
            case on
            case offline
        }
        let modeLock = OSAllocatedUnfairLock<ServerMode>(initialState: .off)

        let fixture = try LoopbackJournalFixture(
            reportDocument: true,
            extraHandler: { method, path in
                let mode = modeLock.withLock { $0 }
                switch (method, path) {
                case ("GET", "/api/system/status"):
                    switch mode {
                    case .off:
                        return ("200 OK", ["Content-Type: application/json"], Data(#"{"capabilities":[]}"#.utf8))
                    case .on:
                        return (
                            "200 OK",
                            ["Content-Type: application/json"],
                            Data(#"{"capabilities":["tiles"],"tiles_pins_rev":"rev1","dashboard_lock_revision":"off"}"#.utf8)
                        )
                    case .offline:
                        return ("500 Internal Server Error", ["Content-Type: application/json"], Data("{}".utf8))
                    }
                case ("GET", "/app/tiles/api/pins"):
                    return (
                        "200 OK",
                        ["Content-Type: application/json", "ETag: \"rev1\""],
                        Data(#"{"pins_rev":"rev1","items":[]}"#.utf8)
                    )
                case ("GET", "/app/tiles/api/tiles/\(tileID)/package"):
                    guard mode == .on else {
                        return ("500 Internal Server Error", ["Content-Type: application/json"], Data("{}".utf8))
                    }
                    return ("200 OK", ["Content-Type: application/json"], Data(packageBody.utf8))
                case ("GET", "/app/tiles/api/blobs/\(manifestCID)"):
                    return ("200 OK", ["Content-Type: application/octet-stream"], manifestBytes)
                case ("GET", "/app/tiles/api/blobs/\(indexCID)"):
                    return ("200 OK", ["Content-Type: text/html; charset=utf-8"], indexHTML)
                case ("POST", "/app/tiles/api/sessions/open"):
                    guard mode == .on else {
                        return ("500 Internal Server Error", ["Content-Type: application/json"], Data("{}".utf8))
                    }
                    return ("200 OK", ["Content-Type: application/json"], Data(openSessionBody.utf8))
                case ("POST", "/app/tiles/api/sessions/ts_0123456789abcdef/close"):
                    return ("200 OK", ["Content-Type: application/json"], Data("{}".utf8))
                default:
                    return nil
                }
            }
        )
        let port = try await fixture.start()
        defer { fixture.stop() }

        let confirmation = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmation,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmation, store: credentials)
        appConfig.seedUITestPairing(deviceID: "journal-live-tiles-test")
        let snapshot = credentials.snapshot()
        let identity = SharedSources.Identity(
            credential: try XCTUnwrap(snapshot.pairingIdentity),
            owner: try XCTUnwrap(snapshot.deviceOwnerID)
        )
        let link = SharedSources.Connection(identity: identity, port: Int(port), epoch: 1)

        let opener = WebTileOpener.shared
        let savedOpenerConfig = opener.config
        let savedOpenerPref = opener.admission.preference
        opener.config = appConfig
        let prefDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let unlockedPref = DashboardLockPreference(directory: prefDir, capability: { (false, nil) }) { _ in false }
        opener.admission.preference = unlockedPref
        defer {
            opener.ownerClosed()
            opener.config = savedOpenerConfig
            opener.admission.preference = savedOpenerPref
            appConfig.tilePins.forget()
            try? FileManager.default.removeItem(at: prefDir)
        }

        // Start OFF and connected with home hidden (`homeVisible == false`, `tileOpen == false`).
        appConfig.tilePins.update(identity: identity, connection: link)
        await appConfig.tilePins.waitForCheckForTesting()
        XCTAssertEqual(appConfig.tilePins.availability, .off)
        XCTAssertFalse(appConfig.tilePins.tilesAvailable)

        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        tunnel.forceConnected(port: Int(port), via: .lan)
        let log = DiagnosticLog()
        let pane = InAppJournalView(presentation: .detail)
            .environment(appConfig)
            .environment(tunnel)
            .environment(PairFlowRouter())
            .environment(log)
            .environment(ConnectionSyncModel(clock: SystemObserverClock()) {
                ConnectionSyncInputs(
                    tunnelState: tunnel.state, reconnectCountdown: nil, isNetworkSatisfied: true,
                    confirmedTransferCount: 0, recentBytesPerSecond: 0, backlogPending: 0, backlogFailed: 0
                )
            })
            .environment(ConnectionStallMonitor(
                store: InMemoryConnectionStallStore(),
                clock: SystemConnectionStallClock(),
                credentials: credentials
            ))
        let controller = UIHostingController(rootView: pane)
        let window = Self.makeHostWindow(for: controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let initialReport = try await self.waitForDocumentReport(from: fixture)
        let webView = try XCTUnwrap(Self.findWKWebView(in: controller.view) ?? Self.findWKWebView(in: window))

        // Open journal alone (home hidden) must keep TilePinsStore polling alive.
        XCTAssertTrue(appConfig.tilePins.isPollingForTesting)
        let initialTypes = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        XCTAssertFalse(initialTypes.contains("tile.open"))
        let darkReply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'live-0', tileId:'\(tileID)'}))",
            contentWorld: .page
        ) as? String
        XCTAssertEqual(darkReply, #"{"type":"unsupported","id":"live-0"}"#)

        // Flip server ON: SPA push to /app/more/ must NOT trigger a status check; SPA push to
        // /app/tiles/ MUST trigger real TilePinsStore.check() and live-update types without reload.
        await appConfig.tilePins.waitForCheckForTesting()
        modeLock.withLock { $0 = .on }
        let statusCountBeforeMore = fixture.requestedPaths.filter { $0 == "/api/system/status" }.count
        _ = try await webView.evaluateJavaScript("history.pushState(null, '', '/app/more/'); true;")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.requestedPaths.filter { $0 == "/api/system/status" }.count, statusCountBeforeMore)
        XCTAssertEqual(appConfig.tilePins.availability, .off)

        _ = try await webView.evaluateJavaScript("history.pushState(null, '', '/app/tiles/'); true;")
        let flippedOn = try await self.waitUntil(timeout: .seconds(5)) {
            let types = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
            return types.contains("tile.open")
        }
        XCTAssertTrue(flippedOn, "mounted InAppJournalView should advertise tile.open after real TilePinsStore flip without reload")
        let timeOriginAfterFlip = try await webView.evaluateJavaScript("performance.timeOrigin") as? Double
        XCTAssertEqual(timeOriginAfterFlip ?? -1, initialReport.timeOrigin, accuracy: Self.timeOriginTolerance)

        // Open succeeds through real WebTileOpener.openFromDashboard.
        let openedReply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'live-1', tileId:'\(tileID)'}))",
            contentWorld: .page
        ) as? String
        XCTAssertEqual(openedReply, #"{"id":"live-1","status":"opened","type":"tile.result"}"#)
        fixture.clearDocumentReport()
        opener.ownerClosed()
        let reloadedAfterClose1 = try await self.waitForDocumentReport(from: fixture)
        XCTAssertEqual(reloadedAfterClose1.address, "/app/tiles/")
        XCTAssertEqual(webView.url?.path(percentEncoded: false), "/app/tiles/")
        XCTAssertGreaterThan(reloadedAfterClose1.timeOrigin, initialReport.timeOrigin)

        // Journal goes offline (.unknown after .on): types keeps tile.open and open returns journal_offline.
        modeLock.withLock { $0 = .offline }
        appConfig.tilePins.check()
        await appConfig.tilePins.waitForCheckForTesting()
        XCTAssertEqual(appConfig.tilePins.availability, .unknown)
        XCTAssertTrue(appConfig.tilePins.tilesAvailable)
        let offlineTypes = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
        XCTAssertTrue(offlineTypes.contains("tile.open"))
        let offlineReply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'live-2', tileId:'\(tileID)'}))",
            contentWorld: .page
        ) as? String
        XCTAssertEqual(offlineReply, #"{"id":"live-2","reason":"journal_offline","status":"unavailable","type":"tile.result"}"#)

        // Immediate recovery back to ON: open succeeds without waiting for the 30s poll interval.
        modeLock.withLock { $0 = .on }
        let recoveredReply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'live-3', tileId:'\(tileID)'}))",
            contentWorld: .page
        ) as? String
        XCTAssertEqual(recoveredReply, #"{"id":"live-3","status":"opened","type":"tile.result"}"#)
        fixture.clearDocumentReport()
        opener.ownerClosed()
        let reloadedAfterClose2 = try await self.waitForDocumentReport(from: fixture)
        XCTAssertEqual(reloadedAfterClose2.address, "/app/tiles/")
        XCTAssertEqual(webView.url?.path(percentEncoded: false), "/app/tiles/")
        XCTAssertGreaterThan(reloadedAfterClose2.timeOrigin, reloadedAfterClose1.timeOrigin)

        // Flip back OFF: tile.open disappears automatically and send() returns unsupported.
        modeLock.withLock { $0 = .off }
        appConfig.tilePins.check()
        await appConfig.tilePins.waitForCheckForTesting()
        let flippedOff = try await self.waitUntil(timeout: .seconds(5)) {
            let types = try await webView.evaluateJavaScript("window.solstoneJournalHost.types") as? [String] ?? []
            return !types.contains("tile.open")
        }
        XCTAssertTrue(flippedOff, "mounted InAppJournalView should drop tile.open when real status returns off")
        let offAgainReply = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'tile.open', id:'live-4', tileId:'\(tileID)'}))",
            contentWorld: .page
        ) as? String
        XCTAssertEqual(offAgainReply, #"{"type":"unsupported","id":"live-4"}"#)
    }

    private func waitUntil(timeout: Duration, condition: @escaping @MainActor () async throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() {
                return true
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }
}

@MainActor
private final class RuntimeJournalRecorder {
    var states: [JournalWebPresentation.LoadState] = []
    var openedURLs: [URL] = []
}

@MainActor
private struct RuntimeJournal {
    let webView: WKWebView
    let window: UIWindow
    let coordinator: JournalWebView.Coordinator

    func teardown() {
        self.coordinator.teardown()
        self.webView.stopLoading()
        self.webView.navigationDelegate = nil
        self.webView.uiDelegate = nil
        self.window.isHidden = true
    }
}

private final class LoopbackJournalFixture: @unchecked Sendable {
    struct DocumentReport: Sendable {
        let address: String
        let title: String
        let timeOrigin: Double
    }

    private let listener: NWListener
    private let reportDocument: Bool
    private let pushAddress: String?
    private let extraHandler: (@Sendable (_ method: String, _ path: String) -> (status: String, headers: [String], body: Data)?)?
    private let queue = DispatchQueue(label: "app.solstone.swift.tests.journal-loopback")
    private let paths = OSAllocatedUnfairLock<[String]>(initialState: [])
    private let admissions = OSAllocatedUnfairLock<[(path: String, admitted: Bool)]>(initialState: [])
    private let startup = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)
    private let report = OSAllocatedUnfairLock<DocumentReport?>(initialState: nil)

    var documentReport: DocumentReport? {
        self.report.withLock { $0 }
    }

    func clearDocumentReport() {
        self.report.withLock { $0 = nil }
    }

    var requestedPaths: [String] {
        self.paths.withLock { $0 }
    }

    var admissionsSnapshot: [(path: String, admitted: Bool)] {
        self.admissions.withLock { $0 }
    }

    init(
        reportDocument: Bool = false,
        pushAddress: String? = nil,
        port: NWEndpoint.Port = .any,
        extraHandler: (@Sendable (_ method: String, _ path: String) -> (status: String, headers: [String], body: Data)?)? = nil
    ) throws {
        self.reportDocument = reportDocument
        self.pushAddress = pushAddress
        self.extraHandler = extraHandler
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        self.listener = try NWListener(using: parameters)
        self.listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        self.listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let port = self.listener.port else {
                    self.resumeStartup(throwing: FixtureError.missingPort)
                    return
                }
                self.resumeStartup(returning: port.rawValue)
            case .failed(let error):
                self.resumeStartup(throwing: error)
            default:
                break
            }
        }
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            self.startup.withLock { $0 = continuation }
            self.listener.start(queue: self.queue)
        }
    }

    func stop() {
        self.listener.cancel()
    }

    private func resumeStartup(returning port: UInt16) {
        let continuation = self.startup.withLock { continuation -> CheckedContinuation<UInt16, any Error>? in
            let value = continuation
            continuation = nil
            return value
        }
        continuation?.resume(returning: port)
    }

    private func resumeStartup(throwing error: any Error) {
        let continuation = self.startup.withLock { continuation -> CheckedContinuation<UInt16, any Error>? in
            let value = continuation
            continuation = nil
            return value
        }
        continuation?.resume(throwing: error)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: self.queue)
        self.receiveRequest(on: connection, accumulated: Data())
    }

    private func receiveRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var requestData = accumulated
            if let data {
                requestData.append(data)
            }
            let headersComplete = requestData.range(of: Data("\r\n\r\n".utf8)) != nil
            if !headersComplete, error == nil, !isComplete {
                self.receiveRequest(on: connection, accumulated: requestData)
                return
            }
            guard error == nil,
                  let request = String(data: requestData, encoding: .utf8),
                  let firstLine = request.components(separatedBy: "\r\n").first,
                  firstLine.hasPrefix("GET ") || (self.extraHandler != nil && firstLine.hasPrefix("POST "))
            else {
                connection.cancel()
                return
            }
            let parts = firstLine.split(separator: " ")
            let method = String(parts[0])
            let target = parts[1]
            let path = String(target.split(separator: "?", maxSplits: 1)[0])
            self.paths.withLock { $0.append(path) }

            let admitted = Self.hasCapabilityCookie(in: request)
            self.admissions.withLock { $0.append((path: path, admitted: admitted)) }

            if !admitted {
                let body = "refused: this connection is missing the solstone app's local secret\n"
                let refusalResponse = "HTTP/1.1 403 Forbidden\r\n"
                    + "Content-Type: text/plain; charset=utf-8\r\n"
                    + "X-SPL-Loopback-Refused: missing\r\n"
                    + "Content-Length: \(body.utf8.count)\r\n"
                    + "Connection: close\r\n\r\n"
                    + body
                connection.send(content: Data(refusalResponse.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            if path == "/test-document",
               let query = URLComponents(string: String(target))?.queryItems,
               let address = query.first(where: { $0.name == "address" })?.value,
               let title = query.first(where: { $0.name == "title" })?.value,
               let timeText = query.first(where: { $0.name == "time" })?.value,
               let time = Double(timeText)
            {
                self.report.withLock { $0 = DocumentReport(address: address, title: title, timeOrigin: time) }
            }
            if let extra = self.extraHandler?(method, path) {
                let raw = Self.httpResponseData(status: extra.status, headers: extra.headers, body: extra.body)
                connection.send(content: raw, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }
            let response = self.response(for: path)
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private static func hasCapabilityCookie(in request: String) -> Bool {
        for line in request.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "cookie"
            else { continue }
            for pair in line[line.index(after: colon)...].split(separator: ";") {
                let trimmed = pair.trimmingCharacters(in: .whitespaces)
                if trimmed == LoopbackCapability.process.cookieHeaderValue {
                    return true
                }
            }
        }
        return false
    }

    private func response(for path: String) -> String {
        let reportScript = self.reportDocument ? """
        fetch('/test-document?' + new URLSearchParams({
            address: location.pathname + location.search + location.hash,
            title: document.title, time: performance.timeOrigin
        }));
        """ : ""
        switch path {
        case "/":
            return Self.httpResponse(status: "302 Found", headers: ["Location: /app/home/"], body: "")
        case "/app/recovered/":
            return Self.httpResponse(
                status: "200 OK",
                headers: ["Content-Type: text/html; charset=utf-8"],
                body: "<!doctype html><html><head><title>journal-recovered</title></head><body>recovered<script>\(reportScript)</script></body></html>"
            )
        case "/app/tiles/":
            return Self.httpResponse(
                status: "200 OK",
                headers: ["Content-Type: text/html; charset=utf-8"],
                body: "<!doctype html><html><head><title>journal-tiles</title></head><body>tiles<script>\(reportScript)</script></body></html>"
            )
        case "/app/home/":
            return Self.httpResponse(
                status: "200 OK",
                headers: ["Content-Type: text/html; charset=utf-8"],
                body: """
                <!doctype html><html><head><title>journal-loading</title></head>
                <body><main id="surface">loading</main>
                <a id="blank" target="_blank" href="https://example.test/blank">outside</a>
                <a id="same" target="_blank" href="/same-authority-target">same authority</a>
                <script src="/static/boot.js"></script></body></html>
                """
            )
        case "/redirect-foreign":
            return Self.httpResponse(status: "302 Found", headers: ["Location: https://example.test/foreign"], body: "")
        case "/same-authority-target":
            return Self.httpResponse(
                status: "200 OK",
                headers: ["Content-Type: text/html; charset=utf-8"],
                body: "<!doctype html><html><head><title>same-authority-target</title></head><body>same</body></html>"
            )
        case "/static/boot.js":
            let push = self.pushAddress.map { "history.pushState(null, '', '\($0)');" } ?? ""
            return Self.httpResponse(
                status: "200 OK",
                headers: ["Content-Type: application/javascript"],
                body: """
                fetch('/api/pulse').then(r => r.json()).then(() => {
                    document.title = 'journal-ready';
                    \(push)
                    \(reportScript)
                });
                """
            )
        case "/test-document":
            return Self.httpResponse(status: "204 No Content", headers: [], body: "")
        case "/api/pulse":
            return Self.httpResponse(
                status: "200 OK",
                headers: ["Content-Type: application/json"],
                body: "{\"ok\":true}"
            )
        default:
            return Self.httpResponse(status: "404 Not Found", headers: [], body: "not found")
        }
    }

    private static func httpResponse(status: String, headers: [String], body: String) -> String {
        let common = [
            "HTTP/1.1 \(status)",
            "Content-Length: \(body.utf8.count)",
            "Connection: close",
        ] + headers
        return common.joined(separator: "\r\n") + "\r\n\r\n" + body
    }

    private static func httpResponseData(status: String, headers: [String], body: Data) -> Data {
        let common = [
            "HTTP/1.1 \(status)",
            "Content-Length: \(body.count)",
            "Connection: close",
        ] + headers
        var data = Data((common.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(body)
        return data
    }
}

private enum FixtureError: Error {
    case missingPort
}
