// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import WebKit
import XCTest

nonisolated final class JournalWebPresentationTests: XCTestCase {
    func testResolvedURLUsesCurrentLivePort() throws {
        let firstURL = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 8080))
        let secondURL = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 9090))

        XCTAssertNotEqual(firstURL, secondURL)
        XCTAssertNil(JournalWebPresentation.resolvedURL(activeLocalPort: nil))
        XCTAssertEqual(firstURL.path, "/")
        XCTAssertEqual(firstURL.absoluteString, "http://127.0.0.1:8080/")
    }

    func testResolvedURLWithPath() throws {
        let healthURL = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 8080, path: "/app/health"))
        XCTAssertEqual(healthURL.absoluteString, "http://127.0.0.1:8080/app/health")

        let defaultURL = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 8080))
        XCTAssertEqual(defaultURL.absoluteString, "http://127.0.0.1:8080/")
    }

    func testLoadStateMapsStartedToLoading() {
        XCTAssertEqual(JournalWebPresentation.loadState(for: .started), .loading)
    }

    func testLoadStateMapsFinishedToLoaded() {
        XCTAssertEqual(JournalWebPresentation.loadState(for: .finished), .loaded)
    }

    func testLoadStateMapsCommittedToLoaded() {
        XCTAssertEqual(JournalWebPresentation.loadState(for: .committed), .loaded)
    }

    func testLoadStateMapsFailureToNonEmptyErrorMessage() {
        let state = JournalWebPresentation.loadState(for: .failed(urlErrorCode: NSURLErrorCannotConnectToHost))

        guard case .error(let message) = state else {
            XCTFail("expected error state")
            return
        }
        XCTAssertFalse(message.isEmpty)
    }

    func testConnectionLostStateHasNonEmptyErrorMessage() {
        guard case .error(let message) = JournalWebPresentation.connectionLostState else {
            XCTFail("expected error state")
            return
        }
        XCTAssertFalse(message.isEmpty)
    }

    @MainActor
    func testTileDismissRefreshesOnlySameOriginTilesRouteWhenEligible() throws {
        let entry = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/app/today/"))
        let otherEntry = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/app/settings/"))
        let tiles = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/app/tiles/"))
        let today = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/app/today/"))
        let otherPort = try XCTUnwrap(URL(string: "http://127.0.0.1:9090/app/tiles/"))
        let userInfoTiles = try XCTUnwrap(URL(string: "http://user:pass@127.0.0.1:8080/app/tiles/"))
        let webView = WKWebView(frame: .zero)
        let coordinator = JournalWebView.Coordinator(diagnosticLog: DiagnosticLog()) { _ in }
        defer { coordinator.teardown() }

        // Seed latestLoad for (entry, reloadToken: 0, navigationToken: 1).
        coordinator.requestLoad(url: entry, reloadToken: 0, navigationToken: 1, webView: webView)

        // First observation seeds the baseline without reloading.
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 3, canRefresh: true, entryURL: entry, navigationToken: 1, currentURL: tiles))
        XCTAssertEqual(coordinator.tileDismissReloadOffset, 0)

        // Same count does not reload.
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 3, canRefresh: true, entryURL: entry, navigationToken: 1, currentURL: tiles))
        XCTAssertEqual(coordinator.tileDismissReloadOffset, 0)

        // Unrelated route, covered/offline, cross-origin, userinfo, and concurrent explicit navigations do not reload.
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 4, canRefresh: true, entryURL: entry, navigationToken: 1, currentURL: today))
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 5, canRefresh: false, entryURL: entry, navigationToken: 1, currentURL: tiles))
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 6, canRefresh: true, entryURL: entry, navigationToken: 1, currentURL: otherPort))
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 7, canRefresh: true, entryURL: entry, navigationToken: 1, currentURL: userInfoTiles))
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 8, canRefresh: true, entryURL: otherEntry, navigationToken: 1, currentURL: tiles))
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 9, canRefresh: true, entryURL: entry, navigationToken: 2, currentURL: tiles))
        XCTAssertEqual(coordinator.tileDismissReloadOffset, 0)

        // Eligible dismiss on /app/tiles/ after SPA nav from /app/today/ bumps reload offset once.
        XCTAssertTrue(coordinator.noteTileDismissIfNeeded(count: 10, canRefresh: true, entryURL: entry, navigationToken: 1, currentURL: tiles))
        XCTAssertEqual(coordinator.tileDismissReloadOffset, 1)
        XCTAssertFalse(coordinator.noteTileDismissIfNeeded(count: 10, canRefresh: true, entryURL: entry, navigationToken: 1, currentURL: tiles))
        XCTAssertEqual(coordinator.tileDismissReloadOffset, 1)

        // dismissTile() when nothing is showing does not bump dismissCount; when showing, bumps once.
        let opener = WebTileOpener.shared
        opener.dismissTile()
        let before = opener.dismissCount
        opener.dismissTile()
        XCTAssertEqual(opener.dismissCount, before)

        opener.present(notice: .closed, tileId: "tl_0123456789abcdef01234567", title: "Probe")
        XCTAssertTrue(opener.isShowing)
        opener.dismissTile()
        XCTAssertFalse(opener.isShowing)
        XCTAssertEqual(opener.dismissCount, before + 1)
        opener.dismissTile()
        XCTAssertEqual(opener.dismissCount, before + 1)
    }
}
