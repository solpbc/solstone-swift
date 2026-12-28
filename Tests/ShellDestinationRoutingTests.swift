// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class ShellDestinationRoutingTests: XCTestCase {
    func testEveryShellDestinationViewBranchIsRealAndStubFree() throws {
        let root = StringLiteralGrepSupport.worktreeRoot()
        let destinationURL = root.appendingPathComponent("Sources/Home/ShellDestination.swift")
        let text = try String(contentsOf: destinationURL, encoding: .utf8)
        let viewStart = try XCTUnwrap(text.range(of: "struct ShellDestinationView: View {"))
        let viewText = String(text[viewStart.lowerBound...])
        let switchStart = try XCTUnwrap(viewText.range(of: "switch self.destination {"))
        let switchEnd = try XCTUnwrap(viewText.range(of: "\n    private func openJournal"))
        let destinationSwitch = viewText[switchStart.lowerBound..<switchEnd.lowerBound]

        let routes = [
            ("case .source(.audio):", "SourceDetailView()"),
            ("case .source(.location):", "LocationSourceDetailView()"),
            ("case .source(.screencast):", "ScreencastSourceDetailView()"),
            ("case .source(.watch):", "WatchSourceDetailView()"),
            ("case .source(.calendar):", "CalendarSourceDetailView()"),
            ("case .source(.obsidian):", "ObsidianSourceDetailView()"),
            ("case .source(.screenshots):", "ScreenshotsSourceDetailView()"),
            ("case .source(.photos):", "PhotosSourceDetailView()"),
            ("case .source(.safari):", "SafariSourceDetailView()"),
            ("case .source(.folders):", "FoldersListView()"),
            ("case .folderDetail(let folderID):", "FolderDetailView(folderID: folderID)"),
            ("case .status:", "StatusPane(presentation: .detail, journalMark: self.journalMark)"),
            ("case .journal:", "InAppJournalView("),
            ("case .journalRecord(let path):", "path: path, isOverTile: true)"),
            ("case .journalSetup:", "JournalLivesPane()"),
            ("case .addMore:", "AddMoreView"),
            ("case .import:", "ImportView()"),
            ("case .onThisDevice:", "OnThisPhoneView()"),
            ("case .shelf:", "ShelfPane("),
            ("case .shelfJournal:", "JournalSettingsPane"),
            ("case .shelfThisDevice:", "ThisDevicePane()"),
            ("case .shelfNotifications:", "NotificationsPane()"),
            ("case .dashboardLock:", "DashboardLockSettings()"),
            ("case .shelfHelp:", "HelpPane()"),
            ("case .shelfAbout:", "AboutPane()"),
            ("case .licenses:", "LicensesPane()"),
            ("case .diagnostics:", "DiagnosticsView()"),
            ("case .problemReports:", "ProblemReportsView()"),
            ("case .pairFlow:", "PairFlowView("),
            ("case .webTile:", "WebTilePane()"),
        ]

        let branchCount = destinationSwitch.components(separatedBy: "\n        case ").count - 1
        XCTAssertEqual(
            branchCount,
            routes.count,
            "add the new ShellDestination case to routes so its detail branch is checked"
        )

        for route in routes {
            let branch = try XCTUnwrap(viewText.range(of: route.0), "missing \(route.0)")
            let branchText = viewText[branch.lowerBound...]
            let nextBranch = branchText.dropFirst().range(of: "\n        case ")
            let body = nextBranch.map { branchText[..<$0.lowerBound] } ?? branchText
            XCTAssertTrue(body.contains(route.1), "\(route.0) does not route to \(route.1)")
        }

        XCTAssertEqual(text.components(separatedBy: "ShellPaneStub(").count - 1, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/Home/ShellPaneStub.swift").path))
    }

    /// A page pushed before anything was chosen lies over the default, which stays under it when
    /// the window has room for only one side.
    @MainActor
    func testAPagePushedOverTheDefaultKeepsItsWayBackWithOneSide() {
        let nav = ShellNavModel()
        nav.paneStack = [.onThisDevice]
        XCTAssertEqual(
            RootShellView.collapsedPhoneDestinations(
                paneRoot: nil, paneStack: nav.paneStack, resolvedRoot: .status
            ),
            [.status, .onThisDevice]
        )
        XCTAssertEqual(
            RootShellView.collapsedPhonePathUpdate(
                paneRoot: nil, paneStack: nav.paneStack, resolvedRoot: .status, written: [.status, .onThisDevice]
            ),
            .ignore
        )
        nav.adoptDefaultRoot(isPaired: true)
        XCTAssertEqual(nav.paneRoot, .status)
        XCTAssertEqual(nav.paneStack, [.onThisDevice])
        XCTAssertEqual(
            RootShellView.collapsedPhoneDestinations(paneRoot: nil, paneStack: [], resolvedRoot: .status), []
        )
        XCTAssertEqual(
            RootShellView.collapsedPhonePathUpdate(
                paneRoot: .status, paneStack: [.onThisDevice], resolvedRoot: .status, written: []
            ),
            .select(nil)
        )
    }
}
