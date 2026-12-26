// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// The shared shell navigation vocabulary. Hashable, Sendable, no View payloads.
///
/// Live iPhone wiring outside the phone stack:
///   leading shelf control → ShelfPane overlay (`dayHome.yourSolstoneEntry`)
///   add-more tile         → SourcesView sheet (`dayHome.sourcesEntry`)
///   import tile           → `ImportView` via `ShellDestination.import`
///                           (`dayHome.importEntry`)
///   journal pill          → InAppJournalView sheet when paired+reachable
///                           (`dayHome.openInJournal`); otherwise JournalLivesSheet
///                           (`dayHome.journalSetup`)
///   status pill           → StatusPane detent sheet (`dayHome.statusPill`)
nonisolated enum ShellDestination: Hashable, Sendable {
    case status
    case journal
    case journalSetup
    case source(SourceRoute)
    case folderDetail(String)
    case addMore
    case `import`
    case onThisDevice
    case shelf
    case shelfJournal
    case shelfThisDevice
    case shelfNotifications
    case shelfHelp
    case shelfAbout
    case dashboardLock
    case licenses
    case diagnostics
    case problemReports
    case pairFlow
    /// A Web Tile on the right, by its journal tile id.
    case webTile(String)
    /// A journal page that a tile opened over itself, by its path. It has a page of its own, so
    /// the journal resting underneath stays where the owner left it.
    case journalRecord(String)

    var shelfTitle: String {
        switch self {
        case .shelfJournal:
            AppStrings.ios_liveactivity_yourjournalsection()
        case .shelfThisDevice:
            AppStrings.ios_home_shelftitle4()
        case .shelfNotifications:
            AppStrings.ios_home_shelftitle3()
        case .shelfHelp:
            AppStrings.ios_home_shelftitle2()
        case .dashboardLock:
            AppStrings.ios_dashboard_title()
        case .shelfAbout:
            AppStrings.ios_home_shelftitle()
        case .status, .journal, .journalSetup, .source, .folderDetail, .addMore, .import, .onThisDevice, .shelf,
             .licenses, .diagnostics, .problemReports, .pairFlow, .webTile, .journalRecord:
            preconditionFailure("shelfTitle is only available for shelf destinations")
        }
    }

    /// The glyph a shelf row carries. Same slot the deck tile fills for a source, so
    /// the shell's two lists are legible the same way.
    @MainActor var shelfGlyph: String {
        switch self {
        case .shelfJournal:
            "book.closed"
        case .shelfThisDevice:
            UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        case .shelfNotifications:
            "bell"
        case .shelfHelp:
            "lifepreserver"
        case .dashboardLock:
            "lock"
        case .shelfAbout:
            "sun.max"
        case .status, .journal, .journalSetup, .source, .folderDetail, .addMore, .import, .onThisDevice, .shelf,
             .licenses, .diagnostics, .problemReports, .pairFlow, .webTile, .journalRecord:
            preconditionFailure("shelfGlyph is only available for shelf destinations")
        }
    }

    var shelfRowIdentifier: String {
        switch self {
        case .shelfJournal:
            "shell.pane.shelf.journal"
        case .shelfThisDevice:
            "shell.pane.shelf.thisDevice"
        case .shelfNotifications:
            "shell.pane.shelf.notifications"
        case .shelfHelp:
            "shell.pane.shelf.help"
        case .dashboardLock:
            "shell.pane.shelf.dashboardLock"
        case .shelfAbout:
            "shell.pane.shelf.about"
        case .status, .journal, .journalSetup, .source, .folderDetail, .addMore, .import, .onThisDevice, .shelf,
             .licenses, .diagnostics, .problemReports, .pairFlow, .webTile, .journalRecord:
            preconditionFailure("shelfRowIdentifier is only available for shelf destinations")
        }
    }
}

/// Whether Home is showing beside this pane, its pill carrying the journal's mark.
/// Set only on the resting journal: a page on top of it has a bar of its own, and with
/// one side there is no Home beside it.
private struct PaneBesideDeckKey: EnvironmentKey { static let defaultValue = false }
/// Whether this is a page on the right side of a window that has room for two.
private struct IsOnRightSideKey: EnvironmentKey { static let defaultValue = false }
/// Whether this is the resting journal with a page the owner opened on top of it.
private struct IsUnderPageKey: EnvironmentKey { static let defaultValue = false }
private struct PushShellDestinationKey: EnvironmentKey { static let defaultValue: (@MainActor (ShellDestination) -> Void)? = nil }
private struct OpenJournalSetupKey: EnvironmentKey { static let defaultValue: (@MainActor () -> Void)? = nil }
extension EnvironmentValues {
    var paneBesideDeck: Bool {
        get { self[PaneBesideDeckKey.self] }
        set { self[PaneBesideDeckKey.self] = newValue }
    }

    var isOnRightSide: Bool {
        get { self[IsOnRightSideKey.self] }
        set { self[IsOnRightSideKey.self] = newValue }
    }

    var isUnderPage: Bool {
        get { self[IsUnderPageKey.self] }
        set { self[IsUnderPageKey.self] = newValue }
    }

    var pushShellDestination: (@MainActor (ShellDestination) -> Void)? {
        get { self[PushShellDestinationKey.self] }
        set { self[PushShellDestinationKey.self] = newValue }
    }

    var openJournalSetupAction: (@MainActor () -> Void)? {
        get { self[OpenJournalSetupKey.self] }
        set { self[OpenJournalSetupKey.self] = newValue }
    }
}

nonisolated enum ShellPanePresentation: Sendable {
    case phoneModal
    case detail

    var isPhoneModal: Bool {
        switch self {
        case .phoneModal:
            true
        case .detail:
            false
        }
    }
}

struct ShellDestinationView: View {
    let destination: ShellDestination
    var journalMark: JournalMark? = nil
    var journalPath: String = "/"
    var journalSocialJoinRequest: PendingSocialJoinState.OpenRequest? = nil
    var journalOpenID: UUID? = nil
    var journalReconnectLocation: JournalWebReconnectLocation? = nil
    var journalPageKeeper: JournalPageKeeper? = nil
    /// The journal resting on the right, rather than one the owner has just opened.
    var journalRests = false
    var onJournalInviteSettled: ((PendingSocialJoinState.OpenRequest, String) -> Void)? = nil
    var onOpenJournal: (() -> Void)? = nil

    @Environment(ShellNavModel.self) private var nav
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        self.content.shellSurface()
    }

    @ViewBuilder
    private var content: some View {
        switch self.destination {
        case .source(.audio):
            SourceDetailView()
        case .source(.location):
            LocationSourceDetailView()
        case .source(.screencast):
            ScreencastSourceDetailView()
        case .source(.watch):
            WatchSourceDetailView()
        case .source(.calendar):
            CalendarSourceDetailView()
        case .source(.obsidian):
            ObsidianSourceDetailView()
        case .source(.screenshots):
            ScreenshotsSourceDetailView()
        case .source(.photos):
            #if SOLSTONE_PHOTOS_LIBRARY
            PhotosSourceDetailView()
            #else
            EmptyView()
            #endif
        case .source(.safari):
            SafariSourceDetailView()
        case .source(.folders):
            FoldersListView()
        case .folderDetail(let folderID):
            FolderDetailView(folderID: folderID)
        case .status:
            StatusPane(presentation: .detail, journalMark: self.journalMark)
        case .journal:
            InAppJournalView(
                mark: self.journalMark,
                presentation: .detail,
                path: self.journalPath,
                socialJoinRequest: self.journalSocialJoinRequest,
                openID: self.journalOpenID,
                sharedReconnectLocation: self.journalReconnectLocation,
                sharedPageKeeper: self.journalPageKeeper,
                rests: self.journalRests,
                onInviteSettled: self.onJournalInviteSettled
            )
        case .journalRecord(let path):
            InAppJournalView(mark: self.journalMark, presentation: .detail, path: path, isOverTile: true)
        case .journalSetup:
            JournalLivesPane()
        case .addMore:
            AddMoreView { route in
                self.nav.paneStack.append(.source(route))
            }
        case .import:
            ImportView()
        case .onThisDevice:
            OnThisPhoneView()
        case .shelf:
            ShelfPane(
                presentation: .detail,
                journalMark: self.journalMark,
                onOpenJournal: { self.openJournal() }
            )
        case .shelfJournal:
            JournalSettingsPane(
                journalMark: self.journalMark,
                onOpenJournal: { self.openJournal() }
            )
        case .shelfThisDevice:
            ThisDevicePane()
        case .shelfNotifications:
            NotificationsPane()
        case .shelfHelp:
            HelpPane()
        case .dashboardLock:
            DashboardLockSettings()
        case .shelfAbout:
            AboutPane()
        case .licenses:
            LicensesPane()
        case .diagnostics:
            DiagnosticsView()
        case .problemReports:
            ProblemReportsView()
        case .webTile:
            WebTilePane()
        case .pairFlow:
            PairFlowView(
                onBack: {
                    self.nav.dismissPairFlowRootIfNeeded()
                    self.dismiss()
                },
                onComplete: {
                    OwnerPairingCompletion.completeOwnerPairing(tunnelManager: self.tunnelManager)
                    self.nav.dismissPairFlowRootIfNeeded()
                    self.dismiss()
                }
            )
        }
    }

    private func openJournal() {
        if let onOpenJournal {
            onOpenJournal()
        } else {
            self.nav.paneStack.append(.journal)
        }
    }
}
