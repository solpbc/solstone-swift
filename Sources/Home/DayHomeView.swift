// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import SolstonePhotosCore
import SwiftUI

nonisolated enum HomeGreetingBand: Equatable, Sendable {
    case morning
    case afternoon
    case lateAfternoon
    case evening
}

nonisolated func isIndonesianCatalogLanguage(_ language: String) -> Bool {
    let primary = language
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "_", with: "-")
        .split(separator: "-")
        .first
    return primary == "id" || primary == "in"
}

nonisolated func isVietnameseCatalogLanguage(_ language: String) -> Bool {
    let primary = language
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "_", with: "-")
        .split(separator: "-")
        .first
    return primary == "vi"
}

nonisolated func greetingBand(forHour hour: Int, language: String = AppStrings.language) -> HomeGreetingBand {
    if (5...11).contains(hour) { return .morning }
    if isIndonesianCatalogLanguage(language) {
        switch hour {
        case 12...14: return .afternoon
        case 15...17: return .lateAfternoon
        default: return .evening
        }
    }
    // Vietnamese afternoon (chiều) lasts until 18:00.
    if isVietnameseCatalogLanguage(language), hour == 17 { return .afternoon }
    if (12...16).contains(hour) { return .afternoon }
    return .evening
}

nonisolated func greeting(forHour hour: Int, language: String = AppStrings.language) -> String {
    switch greetingBand(forHour: hour, language: language) {
    case .morning: return SourceVocabulary.greetingMorning
    case .afternoon: return SourceVocabulary.greetingAfternoon
    case .lateAfternoon: return SourceVocabulary.greetingLateAfternoon
    case .evening: return SourceVocabulary.greetingEvening
    }
}

nonisolated enum DayHomeJournalState: Equatable, Sendable {
    case noJournal
    case linkedOffline
    case linkedOnline

    /// Once paired, the journal door opens the journal in every connection state; the
    /// journal pane itself shows the connection while it waits. Pairing setup is only
    /// the door before a journal exists.
    var opensJournal: Bool { self != .noJournal }
}

nonisolated func dayHomeJournalState(
    isPaired: Bool,
    status: ConnectionSyncStatus
) -> DayHomeJournalState {
    if !isPaired {
        return .noJournal
    }
    switch status {
    case .connectedIdle, .connectedWaiting, .connectedTransferring:
        return .linkedOnline
    case .offline, .connecting, .reconnecting, .unreachable:
        return .linkedOffline
    }
}

/// Fixed measurements the deck grid is laid out from.
///
/// Every number here is either measured from the deck's own modifiers or derived
/// from the others.
nonisolated enum DeckMetrics {
    /// The deck's `.padding()`, 16 pt per side. The grid lays out inside it, so a
    /// column must carry this on top of what the tiles need.
    static let horizontalPadding: CGFloat = 32
    static let tileSpacing: CGFloat = 12

    /// One tile minimum, everywhere. A source tile puts a 44 pt control beside its
    /// label with 14 pt of padding either side, so a tile narrower than this
    /// truncates the source name mid-word rather than merely wrapping it.
    static let tileMinimum: CGFloat = 160

    /// The same with the journal beside Home, where the column is narrower and the tile is drawn
    /// for it: a name may take a second line or a smaller size, and no line is cut.
    static let narrowTileMinimum: CGFloat = 136

    /// The deck never goes wider than this many columns, however much room there is.
    /// Past four, tiles stop reading as a set of things the owner owns and start
    /// reading as a toolbar.
    static let maximumColumns: Int = 4

    /// The column width at which two tiles first fit at the default text size.
    /// Derived, so it cannot drift from `tileMinimum`.
    static var twoColumnThreshold: CGFloat {
        2 * self.tileMinimum + self.tileSpacing + self.horizontalPadding
    }

    /// The widest the journal pill gets where Home has the window to itself.
    static let columnIdeal: CGFloat = 412
}

/// How the deck lays out at one width and text size.
nonisolated struct DeckLayout: Equatable, Sendable {
    /// The scaled minimum width of one tile.
    let tileMinimum: CGFloat
    /// How many equal columns the deck draws: 1 when only one tile fits, 2 at every
    /// phone-portrait width and beside the journal, more on a wide deck up to
    /// `DeckMetrics.maximumColumns`.
    let columnCount: Int
}

private struct AppGroupSnapshotInputs: Equatable {
    let observerState: ObserverState
    let bundle: HomeSourceBundle
    let backlogCount: WatchAwareBacklog
    let hasPendingFolderFiles: Bool
    let keepsGlow: Bool
    let safariHasLoaded: Bool
    let pairing: AppGroupMirror.PairingSnapshot
    let microphonePermission: AppGroupMirror.MicrophonePermissionSnapshot
    let awaitingMarkConfirmation: Bool
    let journalIdentityEpoch: Int
    let journalMark: JournalMark?
    let journalSendConfirmed: Bool
}

func writeObserverWidgetSnapshot(
    mirror: AppGroupMirror,
    pairing: AppGroupMirror.PairingSnapshot,
    microphonePermission: AppGroupMirror.MicrophonePermissionSnapshot,
    session: AppGroupMirror.SessionState,
    sourceStates: [SourceKind: SourceState],
    backlogCount: Int,
    awaitingMarkConfirmation: Bool,
    backlogKnown: Bool = true,
    hasPendingFolderFiles: Bool = false,
    keepsGlow: Bool = false,
    returningToApp: Bool = false
) -> Result<Void, AppGroupMirror.StorageError> {
    mirror.updateSessionAndSources(
        pairing: pairing,
        microphonePermission: microphonePermission,
        session: session,
        sourceStates: sourceStates,
        backlogCount: backlogCount,
        awaitingMarkConfirmation: awaitingMarkConfirmation,
        backlogKnown: backlogKnown,
        backlogMinimum: !backlogKnown,
        hasPendingFolderFiles: hasPendingFolderFiles,
        keepsGlow: keepsGlow,
        returningToApp: returningToApp
    )
}

/// `.body` point sizes over the default, matching what
/// `@ScaledMetric(relativeTo: .body)` computes, but callable from a test at a
/// named `DynamicTypeSize`.
nonisolated func bodyTextScale(for size: DynamicTypeSize) -> CGFloat {
    let points: CGFloat = switch size {
    case .xSmall: 14
    case .small: 15
    case .medium: 16
    case .large: 17
    case .xLarge: 19
    case .xxLarge: 21
    case .xxxLarge: 23
    case .accessibility1: 28
    case .accessibility2: 33
    case .accessibility3: 40
    case .accessibility4: 47
    case .accessibility5: 53
    @unknown default: 17
    }
    return points / 17
}

/// The deck's layout decision, from measured column width and text size alone.
///
/// `columnWidth` is the full width of the column the deck occupies, including the
/// deck's own padding; this function subtracts it.
///
/// `spansFold` is true when a vertical fold runs through the deck (a foldable's
/// inner display). The count is then held even, so the fold falls in a gutter
/// rather than through a tile when the device is half open.
///
/// `besideJournal` is true when Home shares the window. It never has more than two columns then.
nonisolated func deckLayout(
    columnWidth: CGFloat,
    dynamicTypeSize: DynamicTypeSize,
    spansFold: Bool = false,
    besideJournal: Bool = false
) -> DeckLayout {
    let minimum = (besideJournal ? DeckMetrics.narrowTileMinimum : DeckMetrics.tileMinimum)
        * bodyTextScale(for: dynamicTypeSize)
    if dynamicTypeSize.isAccessibilitySize {
        return DeckLayout(tileMinimum: minimum, columnCount: 1)
    }
    let available = columnWidth - DeckMetrics.horizontalPadding
    // As many equal columns as the width honestly holds, capped. Two is the answer
    // at every phone-portrait width; a landscape phone is twice
    // that wide, and holding it to two there pushed the last tiles off a screen only
    // ~390 pt tall — the deck's whole job is to show every source at once.
    let fits = Int((available + DeckMetrics.tileSpacing) / (minimum + DeckMetrics.tileSpacing))
    var count = max(1, min(besideJournal ? 2 : DeckMetrics.maximumColumns, fits))
    if spansFold && count > 1 && count % 2 == 1 {
        count -= 1
    }
    return DeckLayout(tileMinimum: minimum, columnCount: count)
}

/// The narrowest Home beside the journal that holds two tiles across at this text size.
nonisolated func deckWidth(forTwoTilesAt dynamicTypeSize: DynamicTypeSize) -> CGFloat {
    let tile = DeckMetrics.narrowTileMinimum * bodyTextScale(for: dynamicTypeSize)
    return (2 * tile + DeckMetrics.tileSpacing + DeckMetrics.horizontalPadding).rounded(.up)
}

nonisolated struct ActivePeriodicRefreshGate: Equatable, Sendable {
    private(set) var hasLeftActive = false

    mutating func handleScenePhase(_ phase: ScenePhase, isVisible: Bool = true) -> Bool {
        if phase == .active && isVisible {
            if self.hasLeftActive {
                self.hasLeftActive = false
                return true
            }
            return false
        }
        self.hasLeftActive = true
        return false
    }
}

/// All time-derived presentation values rendered by `DayHomeView`. The 30-second periodic
/// tick only bumps `DayHomeView`'s tick generation when this signature differs from the last
/// rendered pass, suppressing idle view invalidations while every real render reads fresh
/// wall-clock time.
nonisolated struct DayHomeTickSignature: Equatable, Sendable {
    let greeting: HomeGreetingBand
    let effectiveWatch: Source?
    let calendarSharedRelative: String?
    let calendarSharedSpokenRelative: String?
    let obsidianSharedRelative: String?
    let obsidianSharedSpokenRelative: String?
    let screencastSystemEndedVisible: Bool

    static func make(
        now: Date,
        effectiveWatch: Source?,
        calendarSharedTime: Date? = nil,
        obsidianSharedTime: Date? = nil,
        screencastSystemEndedAt: Date? = nil,
        calendar: Calendar = .current,
        language: String = AppStrings.language
    ) -> DayHomeTickSignature {
        let calendarRelative = Self.sharedSourceRelative(time: calendarSharedTime, now: now, calendar: calendar)
        let obsidianRelative = Self.sharedSourceRelative(time: obsidianSharedTime, now: now, calendar: calendar)
        return DayHomeTickSignature(
            greeting: greetingBand(forHour: calendar.component(.hour, from: now), language: language),
            effectiveWatch: effectiveWatch,
            calendarSharedRelative: calendarRelative?.visual,
            calendarSharedSpokenRelative: calendarRelative?.spoken,
            obsidianSharedRelative: obsidianRelative?.visual,
            obsidianSharedSpokenRelative: obsidianRelative?.spoken,
            screencastSystemEndedVisible: screencastSystemEndedAt.map {
                now.timeIntervalSince($0) <= ScreencastManager.systemEndedVisibleWindowSeconds
            } ?? false
        )
    }

    private static func sharedSourceRelative(
        time: Date?,
        now: Date,
        calendar: Calendar
    ) -> (visual: String, spoken: String)? {
        guard let time else { return nil }
        return SharedSourceCopy.relativeFields(for: time, now: now, calendar: calendar)
    }
}

/// Non-`@Observable` reference box holding the most recently rendered `DayHomeTickSignature`
/// so `DayHomeView.body` can record what it painted without mutating SwiftUI state, and
/// `handlePeriodicTick` can compare against the actual rendered pass rather than a stale
/// stored timestamp.
@MainActor
final class DayHomePeriodicTickTracker {
    private(set) var lastRendered: DayHomeTickSignature?

    func recordRendered(_ signature: DayHomeTickSignature) {
        self.lastRendered = signature
    }

    func shouldRedraw(for nextSignature: DayHomeTickSignature) -> Bool {
        nextSignature != self.lastRendered
    }
}

private struct ActivePeriodicRefreshModifier: ViewModifier {
    let interval: Duration
    let isVisible: Bool
    let update: @MainActor () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var gate = ActivePeriodicRefreshGate()

    private var isRunning: Bool {
        self.scenePhase == .active && self.isVisible
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: self.isRunning) { _, running in
                if !running {
                    _ = self.gate.handleScenePhase(self.scenePhase, isVisible: self.isVisible)
                }
            }
            .task(id: self.isRunning) {
                let shouldRefreshImmediately = self.gate.handleScenePhase(
                    self.scenePhase,
                    isVisible: self.isVisible
                )
                guard self.isRunning else { return }
                if shouldRefreshImmediately {
                    self.update()
                }
                await refreshNowPeriodically(interval: self.interval, update: self.update)
            }
    }
}

extension View {
    func refreshPeriodicallyWhileActive(
        every interval: Duration = .seconds(30),
        isVisible: Bool = true,
        update: @escaping @MainActor () -> Void
    ) -> some View {
        self.modifier(ActivePeriodicRefreshModifier(interval: interval, isVisible: isVisible, update: update))
    }
}

func refreshNowPeriodically(
    interval: Duration = .seconds(30),
    update: @escaping @MainActor () -> Void
) async {
    while !Task.isCancelled {
        try? await Task.sleep(for: interval)
        guard !Task.isCancelled else {
            return
        }
        update()
    }
}

/// Caps its content's width even when the container asks for the ideal size, as a toolbar does.
private struct WidthCap: Layout {
    let width: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(self.capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // The proposal it was measured with, so that a view with a choice makes the same one again.
        subviews.first?.place(at: bounds.origin, proposal: self.capped(proposal))
    }

    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        guard let width else { return proposal }
        return ProposedViewSize(width: min(proposal.width ?? width, width), height: proposal.height)
    }
}

struct DayHomeView: View {
    let journalState: DayHomeJournalState
    let journalMark: JournalMark?
    let homeChrome: Namespace.ID
    let onOpenJournal: () -> Void
    let onOpenJournalSetup: () -> Void
    let onOpenSources: () -> Void
    let onOpenYourSolstone: () -> Void
    let onOpenStatus: () -> Void
    let sourcesBadgeVisible: Bool
    var shelfOpen: Bool = false
    /// Beside the right side, in a window with room for both.
    var inSplitSidebar: Bool = false
    /// How wide Home is, known before it has been laid out.
    var sideWidth: CGFloat = 0
    /// What the window's own buttons take of the bar.
    var windowCorner: CGFloat = 0
    var isTuckedAway: Bool = false
    /// True from the first frame the full-screen phone journal is visible on screen until settled
    /// closed, so Home's journal button hides immediately and the mark never shows twice.
    var journalHidesHomePill: Bool = false
    /// True while the full-screen phone journal is settled open covering Home.
    var journalCoversHome: Bool = false
    var homeScrollBox: HomeScrollViewBox? = nil
    var onJournalPillFrameChange: ((CGRect) -> Void)? = nil

    @Environment(AppConfig.self) private var appConfig
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppGroupMirror.self) private var appGroupMirror
    @Environment(ConnectionStallMonitor.self) private var connectionStallMonitor
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @Environment(ObserverManager.self) private var observerManager
    @Environment(ObserverSourcePauseState.self) private var observerSourcePauseState
    @Environment(LocationManager.self) private var locationManager
    @Environment(ScreencastManager.self) private var screencastManager
    @WatchPipelineInputReader private var watchPipelineInputs
    @Environment(WatchLink.self) private var watchLink
    @Environment(GarminWatchManager.self) private var garminWatchManager: GarminWatchManager?
    @Environment(MobileSegmentTransferHolder.self) private var mobileSegmentTransferHolder
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder
    @Environment(CalendarTransferHolder.self) private var calendarTransferHolder: CalendarTransferHolder?
    @Environment(CalendarSourceHandle.self) private var calendarSourceHandle: CalendarSourceHandle?
    @Environment(ObsidianTransferHolder.self) private var obsidianTransferHolder: ObsidianTransferHolder?
    @Environment(ObsidianSourceHandle.self) private var obsidianSourceHandle: ObsidianSourceHandle?
    @Environment(ScreenshotsSourceHandle.self) private var screenshotsSourceHandle: ScreenshotsSourceHandle?
    #if SOLSTONE_PHOTOS_LIBRARY
    @Environment(PhotosLibrarySourceHandle.self) private var photosSourceHandle: PhotosLibrarySourceHandle?
    #endif
    @Environment(FoldersSourceHandle.self) private var foldersSourceHandle: FoldersSourceHandle?
    @Environment(SafariSourceModel.self) private var safariSource: SafariSourceModel?
    @Environment(ShareTransferHolder.self) private var shareTransferHolder
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen: PendingJournalOpenState?
    @Environment(ShellNavModel.self) private var nav: ShellNavModel?
    @Environment(GlowCurtainCoordinator.self) private var glowCurtain: GlowCurtainCoordinator?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.calendar) private var calendar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var journalPillFocused: Bool
    /// The full width of the column the deck occupies, including the deck's own
    /// padding. Measured on the scroll view so the value cannot depend on which
    /// side of `.padding()` the geometry read sits.
    @State private var deckColumnWidth: CGFloat = 0
    /// A vertical fold runs through the deck. Inactive folds count: a flat inner
    /// display can be half-folded at any moment, and the grid must not jump then.
    @State private var deckSpansFold = false
    /// The strip beside the page that holds the clock on a shut iPhone Duo. There's no bar above the
    /// greeting there: it shares the row with the status.
    @State private var sideStrip: CGFloat = 0
    /// Bumped only when a periodic tick observes a changed `DayHomeTickSignature`.
    @State private var periodicTickGeneration: UInt64 = 0
    @State private var lastRenderedTick = DayHomePeriodicTickTracker()
    @State private var screencastStartRequest = 0
    @State private var quietFoldExpanded = false
    @AccessibilityFocusState private var hideHomeFocused: Bool
    /// This device's saved order for home's cards, for the journal it is paired with.
    @State private var savedOrder: [HomeCardKey] = []
    @State private var dropTarget: HomeCardKey?

    private func greetingText(now: Date) -> String {
        greeting(forHour: Calendar.current.component(.hour, from: now))
    }

    /// In regular width (split sidebar or wide full-width stack), the system bar
    /// either squeezes the title inline beside the shelf, status, and sidebar
    /// controls (truncating longer greetings) or drops large-title expansion across
    /// split-to-stack transitions. Drawing the greeting at the top of the deck keeps
    /// the display hierarchy intact and leaves the toolbar uncrowded.
    private var usesInContentGreeting: Bool {
        self.inSplitSidebar || self.horizontalSizeClass == .regular
    }

    var body: some View {
        let _ = self.periodicTickGeneration
        let renderNow = Date()
        let greetingText = self.greetingText(now: renderNow)
        let hideHoistedChrome = self.hidesHoistedChromeFromAccessibility || self.journalCoversHome
        let homeHiddenOffscreen = self.glowCurtain?.isHomeHiddenOffscreen == true
        let statusBelowTitle = self.statusIsBelowTitle
        let bundle = self.bundle(now: renderNow)
        let partition = self.deckPartition(bundle: bundle)
        let _ = self.lastRenderedTick.recordRendered(
            self.tickSignature(at: renderNow, effectiveWatch: bundle.watch, primaryTiles: partition.primaryTiles)
        )
        ScrollView {
            VStack(alignment: .leading, spacing: ShellMetrics.gutter) {
                if self.usesInContentGreeting {
                    ShellTitle(greetingText, size: 32, relativeTo: .largeTitle)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
                if statusBelowTitle {
                    self.statusPill(
                        hidden: self.hidesHoistedChromeFromAccessibility,
                        statusBelowTitle: statusBelowTitle,
                        now: renderNow
                    )
                }
                if !self.appConfig.isPaired && self.backlogCount.knownCount > 0 {
                    Button(action: self.onOpenStatus) {
                        Label(
                            LocalWaiting.title(self.backlogCount.knownCount, known: self.backlogCount.isKnown),
                            systemImage: "tray.full"
                        )
                        .accessibilityLabel(self.backlogCount.isKnown
                            ? LocalWaiting.title(self.backlogCount.knownCount, known: true)
                            : self.backlogCount.spokenCount)
                        .foregroundStyle(.primary)
                        .font(.body.weight(.medium))
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(Color.deckSurface, in: RoundedRectangle(cornerRadius: 14))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("dayHome.localWaiting")
                }
                self.deckGrid(cards: self.deckCards(primaryTiles: partition.primaryTiles), now: renderNow)
                if !partition.quietFoldRows.isEmpty {
                    self.quietFoldCard(rows: partition.quietFoldRows)
                }
                if !self.appConfig.isPaired && !self.inSplitSidebar {
                    VStack(spacing: 12) {
                        CreateJournalButton(identifier: "dayHome.createJournal")
                            .buttonStyle(JournalSetupPrimaryButtonStyle())
                        Button {
                            if let nav = self.nav {
                                nav.selectFromDeck(.pairFlow)
                            } else {
                                self.onOpenJournalSetup()
                            }
                        } label: {
                            ZStack {
                                Color.clear
                                Text(AppStrings.ios_onboarding_havejournal())
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(self.colorScheme == .dark ? Color.solOrange : Color.textOrangeAA)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                        .accessibilityIdentifier("dayHome.journalSetup")
                    }
                    .padding(.top, 8)
                }
            }
            .padding(ShellMetrics.screenMargin)
            .padding(.bottom, 24)
            // The deck is the container its tiles are concentric within. Without this
            // `ConcentricRectangle` has no container to derive from and every tile
            // renders as a hard-cornered rectangle, which is what shipped.
            .containerShape(.rect(cornerRadius: ShellMetrics.containerRadius))
            .background {
                GlowPullDownAnchor()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if let homeScrollBox = self.homeScrollBox {
                    HomeScrollViewAnchor(box: homeScrollBox)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .modifier(GlowEntry())
        // On the page, not the tile: a tile in the lazy grid can leave the screen
        // (a pushed source page) and take a sheet presented from it along.
        .screencastStartFlow(request: self.screencastStartRequest)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { self.deckColumnWidth = $0 }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.trailing
        } action: { self.sideStrip = $0 }
        .onGeometryChange(for: Bool.self) { proxy in
            if #available(iOS 27.1, *) {
                return proxy.reservedRegions(kind: .division, options: .includeInactive)
                    .contains { $0.frame.height > $0.frame.width }
            }
            return false
        } action: { self.deckSpansFold = $0 }
        .accessibilityIdentifier("dayHome.surface")
        .safeAreaBar(edge: .bottom) {
            if self.appConfig.isPaired {
                // Hiding the pill from assistive tech doesn't take it out of this bar, so it goes.
                // Also removed from the first frame the phone journal moves on screen so the mark
                // never appears twice while rising or falling.
                if homeHiddenOffscreen || self.isTuckedAway || self.journalCoversHome || self.journalHidesHomePill {
                    Color.clear
                        .frame(maxWidth: self.journalPillLimit, minHeight: 58)
                        .frame(maxWidth: .infinity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    self.journalPill(hidden: hideHoistedChrome)
                        .frame(maxWidth: self.journalPillLimit)
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            self.onJournalPillFrameChange?(frame)
                        }
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(hideHoistedChrome)
                }
            }
        }
        .navigationTitle(self.usesInContentGreeting ? "" : greetingText)
        .navigationBarTitleDisplayMode(self.usesInContentGreeting ? .inline : .large)
        .toolbar {
            if !self.shelfOpen {
                ToolbarItem(placement: .topBarLeading) {
                    self.shelfButton(hidden: hideHoistedChrome)
                }
            }
            if !statusBelowTitle {
                ToolbarItem(placement: .topBarTrailing) {
                    self.statusPill(hidden: hideHoistedChrome, statusBelowTitle: statusBelowTitle, now: renderNow)
                }
            }
            if self.inSplitSidebar {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button { self.nav?.hideHome() } label: {
                        Label(AppStrings.ios_shell_hidehome(), systemImage: "sidebar.left")
                    }
                    .accessibilityFocused(self.$hideHomeFocused)
                    .accessibilityHidden(hideHoistedChrome)
                    .accessibilityIdentifier("dayHome.hideHome")
                }
            }
        }
        // Draw inside this native navigation content host. With two sides each of them
        // receives a clipped piece of the root host's one global SunArc scene.
        .background(SunArcContentBackground().ignoresSafeArea())
        .refreshPeriodicallyWhileActive(isVisible: !self.isTuckedAway && !self.journalCoversHome) {
            self.handlePeriodicTick()
        }
        .task(id: self.orderScope) {
#if DEBUG
            HomeDeckOrderStore.resetForUITestOnce()
#endif
            self.savedOrder = HomeDeckOrderStore().load(scope: self.orderScope)
        }
        .onAppear { self.appConfig.tilePins.setHomeVisible(!self.isTuckedAway) }
        .onChange(of: self.isTuckedAway) { _, isTuckedAway in
            self.appConfig.tilePins.setHomeVisible(!isTuckedAway)
            if !isTuckedAway { self.hideHomeFocused = true }
        }
        .onDisappear { self.appConfig.tilePins.setHomeVisible(false) }
        .onChange(of: self.pendingJournalOpen?.dismissCount) { _, _ in
            if !self.shelfOpen && (self.nav?.isTopParked == true || !(self.nav?.hasTop ?? false)) {
                self.journalPillFocused = true
            }
        }
        .task(id: self.appGroupSnapshotInputs(bundle: bundle)) {
            self.writeWidgetSnapshot(bundle: bundle)
        }
        .onChange(of: self.scenePhase) { _, phase in
            if phase == .active { self.writeWidgetSnapshot(bundle: bundle, returningToApp: true) }
        }
    }

    private func writeWidgetSnapshot(bundle: HomeSourceBundle, returningToApp: Bool = false) {
        guard self.safariSource?.hasLoaded != false else { return }
        _ = writeObserverWidgetSnapshot(
            mirror: self.appGroupMirror,
            pairing: self.appGroupPairing,
            microphonePermission: self.appGroupMicrophonePermission,
            session: self.appGroupSessionState,
            sourceStates: self.appGroupSourceStates(bundle: bundle),
            backlogCount: self.backlogCount.knownCount,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
            backlogKnown: self.backlogCount.isKnown,
            hasPendingFolderFiles: self.hasPendingFolderFiles,
            keepsGlow: self.keepsGlow,
            returningToApp: returningToApp
        )
    }
}

private extension DayHomeView {
    func tickSignature(
        at date: Date,
        effectiveWatch: Source?,
        primaryTiles: [HomeDeckItem]
    ) -> DayHomeTickSignature {
        let calendarSharedTime: Date? = {
            guard primaryTiles.contains(where: { $0.route == .calendar && $0.source.offersRemoteSourceCard }),
                  let device = self.appConfig.sharedSources.others("calendar").first,
                  let entry = device.sources.first
            else { return nil }
            return entry.time(seen: device.device_last_seen_at)
        }()
        let obsidianSharedTime: Date? = {
            guard self.obsidianTransferHolder?.choosingVault != true,
                  primaryTiles.contains(where: { $0.route == .obsidian && $0.source.offersRemoteSourceCard }),
                  let device = self.appConfig.sharedSources.others("obsidian").first,
                  let entry = device.sources.first
            else { return nil }
            return entry.time(seen: device.device_last_seen_at)
        }()
        return DayHomeTickSignature.make(
            now: date,
            effectiveWatch: effectiveWatch,
            calendarSharedTime: calendarSharedTime,
            obsidianSharedTime: obsidianSharedTime,
            screencastSystemEndedAt: self.screencastManager.systemEndedAt
        )
    }

    func handlePeriodicTick(now nextNow: Date = Date()) {
        let bundle = self.bundle(now: nextNow)
        let partition = self.deckPartition(bundle: bundle)
        let nextSignature = self.tickSignature(
            at: nextNow,
            effectiveWatch: bundle.watch,
            primaryTiles: partition.primaryTiles
        )
        if self.lastRenderedTick.shouldRedraw(for: nextSignature) {
            self.periodicTickGeneration &+= 1
        }
    }

    func bundle(now: Date) -> HomeSourceBundle {
        let watchLane = self.watchPipelineInputs.lane(now: now)
        let effectiveWatch = effectiveWatchSourceModel(
            watchLane: watchLane,
            appleWatchPaired: self.watchLink.isPaired,
            garminManager: self.garminWatchManager,
            isJournalPaired: self.appConfig.isPaired,
            waitingOnPhoneCount: self.watchUploaderHolder.pendingCount,
            now: now
        )
        return makeHomeSourceBundle(
            isJournalPaired: self.appConfig.isPaired,
            observerManager: self.observerManager,
            observerSourcePauseState: self.observerSourcePauseState,
            locationManager: self.locationManager,
            screencastManager: self.screencastManager,
            watchLane: watchLane,
            watchOverride: effectiveWatch
        )
    }

    func appGroupSnapshotInputs(bundle: HomeSourceBundle) -> AppGroupSnapshotInputs {
        AppGroupSnapshotInputs(
            observerState: self.observerManager.state,
            bundle: bundle,
            backlogCount: self.backlogCount,
            hasPendingFolderFiles: self.hasPendingFolderFiles,
            keepsGlow: self.keepsGlow,
            safariHasLoaded: self.safariSource?.hasLoaded != false,
            pairing: self.appGroupPairing,
            microphonePermission: self.appGroupMicrophonePermission,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
            journalIdentityEpoch: self.appConfig.journalIdentityEpoch,
            journalMark: self.journalMark,
            journalSendConfirmed: self.appConfig.journalSendConfirmed
        )
    }

    private var journalIdentity: JournalIdentity {
        JournalIdentity.select(
            isPaired: self.appConfig.isPaired,
            sendConfirmed: self.appConfig.journalSendConfirmed,
            mark: self.journalMark
        )
    }

    var appGroupPairing: AppGroupMirror.PairingSnapshot {
        let name: String? = switch self.journalIdentity {
        case .mark(let mark): journalPaneTitle(mark: mark)
        case .generic, .awaitingConfirmation, .unavailable: nil
        }
        if self.appConfig.pendingKeyedMark {
            return .init(journalName: nil, isPaired: false, pendingKeyedMark: true)
        }
        return AppGroupMirror.PairingSnapshot(
            journalName: name,
            isPaired: self.appConfig.isPaired,
            identity: self.appConfig.isPaired ? self.appConfig.journalVersion.identity : nil
        )
    }

    var appGroupMicrophonePermission: AppGroupMirror.MicrophonePermissionSnapshot {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            .granted
        case .undetermined:
            .undetermined
        case .denied:
            .denied
        @unknown default:
            .denied
        }
    }

    var appGroupSessionState: AppGroupMirror.SessionState {
        guard case .active(let session) = self.observerManager.state else {
            return .notLive
        }
        return .live(mode: session.mode, startedAt: session.startedAt)
    }

    // Only sources supported by the widget picker publish glyph states here.
    func appGroupSourceStates(bundle: HomeSourceBundle) -> [SourceKind: SourceState] {
        let sources = [
            bundle.audio,
            bundle.location,
            bundle.screencast,
        ] + (bundle.watch.map { [$0] } ?? [])
        return Dictionary(uniqueKeysWithValues: sources.map { ($0.kind, $0.state) })
    }

    var layout: DeckLayout {
        deckLayout(
            columnWidth: self.deckColumnWidth,
            dynamicTypeSize: self.dynamicTypeSize,
            spansFold: self.deckSpansFold,
            besideJournal: self.inSplitSidebar
        )
    }

    /// Beside the journal it is as wide as the tiles above it, on any Home.
    private var journalPillLimit: CGFloat { self.inSplitSidebar ? .infinity : DeckMetrics.columnIdeal }

    /// See `narrowTileWidth`.
    var narrowTileWidth: CGFloat? {
        guard self.inSplitSidebar, self.deckColumnWidth > 0 else { return nil }
        let columns = CGFloat(self.layout.columnCount)
        let tiles = self.deckColumnWidth - DeckMetrics.horizontalPadding - DeckMetrics.tileSpacing * (columns - 1)
        return tiles / columns
    }

    /// Two equal columns, or one. `.adaptive` was letting the grid pick a column
    /// count per row, which is what produced the ragged deck; the contract calls for
    /// an even grid, so the columns are fixed and equal.
    var gridColumns: [GridItem] {
        let layout = self.layout
        return Array(
            repeating: GridItem(.flexible(), spacing: DeckMetrics.tileSpacing),
            count: max(1, layout.columnCount)
        )
    }

    func deckItems(bundle: HomeSourceBundle) -> [HomeDeckItem] {
        var items: [HomeDeckItem] = [
            HomeDeckItem(route: .audio, source: bundle.audio),
            HomeDeckItem(route: .location, source: bundle.location),
            HomeDeckItem(route: .screencast, source: bundle.screencast),
        ]
        if !self.appConfig.isPaired {
            items.swapAt(1, 2)
        }
        if let handle = self.calendarSourceHandle {
            items.append(HomeDeckItem(
                route: .calendar,
                source: makeCalendarSource(handle.source, isJournalPaired: self.appConfig.isPaired)
            ))
        }
        if let handle = self.obsidianSourceHandle {
            items.append(HomeDeckItem(
                route: .obsidian,
                source: makeObsidianSource(handle.source, isJournalPaired: self.appConfig.isPaired)
            ))
        }
        if let handle = self.screenshotsSourceHandle {
            items.append(HomeDeckItem(
                route: .screenshots,
                source: makeScreenshotsSource(handle.source)
            ))
        }
        #if SOLSTONE_PHOTOS_LIBRARY
        if let handle = self.photosSourceHandle {
            items.append(HomeDeckItem(
                route: .photos,
                source: makePhotosSource(handle.source)
            ))
        }
        #endif
        if let handle = self.foldersSourceHandle {
            items.append(HomeDeckItem(
                route: .folders,
                source: makeFoldersSource(handle.source)
            ))
        }
        if let safari = self.safariSource {
            items.append(HomeDeckItem(
                route: .safari,
                source: safariSourceModel(
                    snapshot: safari.snapshot,
                    extensionOn: safari.extensionOn,
                    isJournalPaired: self.appConfig.isPaired,
                    hasLoaded: safari.hasLoaded,
                    everSetUp: safari.everSetUp
                )
            ))
        }
        if let watch = bundle.watch {
            items.append(HomeDeckItem(route: .watch, source: watch))
        }
#if DEBUG
        return Self.applyingUITestActiveSourceOverrides(to: items)
#else
        return items
#endif
    }

    func deckPartition(bundle: HomeSourceBundle) -> HomeDeckPartition {
        HomeDeckPartition.partition(self.deckItems(bundle: bundle), localStart: !self.appConfig.isPaired)
    }

    /// The pairing this device's order belongs to. Unpaired is its own scope.
    var orderScope: String {
        let identity = self.appConfig.isPaired && self.appConfig.journalSendConfirmed
            ? self.appConfig.sharedSources.currentIdentity
            : nil
        return HomeDeckOrderStore.scope(for: identity)
    }

    /// Sources on the grid and pinned tiles, in this device's order. While tiles are
    /// dark, sources stay in today's order and no arranging is offered. Tiles never fold,
    /// and they don't count toward the fold.
    func deckCards(primaryTiles: [HomeDeckItem]) -> [HomeDeckCard] {
        guard self.appConfig.tilePins.tilesLit else {
            return primaryTiles.map(HomeDeckCard.source)
        }
        return HomeDeckOrder.apply(saved: self.savedOrder, sources: primaryTiles, pins: self.appConfig.tilePins.pins)
    }

    func saveOrder(_ keys: [HomeCardKey], moved key: HomeCardKey) {
        self.savedOrder = keys
        HomeDeckOrderStore().save(keys, scope: self.orderScope)
        if let place = HomeDeckOrder.position(of: key, in: keys) {
            AccessibilityNotification.Announcement(
                AppStrings.ios_home_tile_a11y_moved("\(place.position)", "\(place.count)")
            ).post()
        }
    }

    func deckGrid(cards: [HomeDeckCard], now: Date) -> some View {
        let arranging = self.appConfig.tilePins.tilesLit
        return LazyVGrid(columns: self.gridColumns, spacing: 12) {
            ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                self.cardView(for: card, now: now)
                    .modifier(HomeCardArranging(
                        enabled: arranging,
                        key: card.key,
                        canMoveEarlier: index > 0,
                        canMoveLater: index < cards.count - 1,
                        isDropTarget: self.dropTarget == card.key,
                        onMove: { step in
                            guard let keys = HomeDeckOrder.moving(card.key, by: step, in: cards) else { return }
                            self.saveOrder(keys, moved: card.key)
                        },
                        onDrop: { dragged in
                            self.dropTarget = nil
                            guard let keys = HomeDeckOrder.dropping(dragged, onto: card.key, in: cards) else { return }
                            self.saveOrder(keys, moved: dragged)
                        },
                        onTargeted: { targeted in
                            if targeted {
                                self.dropTarget = card.key
                            } else if self.dropTarget == card.key {
                                self.dropTarget = nil
                            }
                        },
                        onUnpin: self.unpinAction(for: card)
                    ))
            }
            HomeImportTile()
            HomeAddMoreTile(badgeVisible: self.sourcesBadgeVisible) {
                self.onOpenSources()
            }
        }
        .environment(\.narrowTileWidth, self.narrowTileWidth)
    }

    @ViewBuilder
    func cardView(for card: HomeDeckCard, now: Date) -> some View {
        switch card {
        case .source(let item):
            self.tileView(for: item, now: now)
        case .tile(let pin):
            HomePinnedTileCard(
                pin: pin,
                iconData: self.appConfig.tilePins.iconData(for: pin),
                offline: self.appConfig.tilePins.isUnreachable
            )
        }
    }

    func unpinAction(for card: HomeDeckCard) -> (() -> Void)? {
        guard case .tile(let pin) = card else { return nil }
        return {
            Task { _ = await self.appConfig.tilePins.unpin(tileID: pin.tileID) }
        }
    }

    @ViewBuilder
    func tileView(for item: HomeDeckItem, now: Date) -> some View {
        switch item.route {
        case .audio:
            let audioPresentation = audioOwnerPresentation(
                observerState: self.observerManager.state,
                ownerPaused: self.observerSourcePauseState.isPaused,
                enrolled: self.observerManager.isEnrolled,
                microphoneTaken: self.observerManager.microphoneTakenPause
            )
            HomeSourceTile(
                source: item.source,
                route: .audio,
                control: .toggle,
                isOn: self.audioIsOn,
                switchDisabled: !audioPresentation.switchEnabled
            )
        case .location:
            HomeSourceTile(
                source: item.source,
                route: .location,
                control: .toggle,
                isOn: self.locationIsOn,
                switchDisabled: self.locationManager.incompleteChoice != nil
            )
        case .screencast:
            HomeSourceTile(
                source: item.source,
                route: .screencast,
                control: .toggle,
                isOn: self.screencastIsOn
            )
        case .calendar:
            if let handle = self.calendarSourceHandle {
                HomeSourceTile(
                    source: item.source,
                    route: .calendar,
                    control: calendarTileControl(CalendarSourceStatus(state: handle.source.state)),
                    isOn: self.calendarIsOn(handle.source),
                    otherDevices: item.source.offersRemoteSourceCard ? self.appConfig.sharedSources.others("calendar") : [],
                    now: now
                )
            }
        case .obsidian:
            if let handle = self.obsidianSourceHandle {
                HomeSourceTile(
                    source: item.source,
                    route: .obsidian,
                    control: obsidianTileControl(handle.source.status),
                    isOn: self.obsidianIsOn(handle.source),
                    otherDevices: item.source.offersRemoteSourceCard && self.obsidianTransferHolder?.choosingVault != true ? self.appConfig.sharedSources.others("obsidian") : [],
                    now: now
                )
            }
        case .screenshots:
            if let handle = self.screenshotsSourceHandle {
                HomeSourceTile(
                    source: item.source,
                    route: .screenshots,
                    control: screenshotsTileControl(handle.source.snapshot.view),
                    isOn: self.screenshotsIsOn(handle.source)
                )
            }
        case .photos:
            #if SOLSTONE_PHOTOS_LIBRARY
            if let handle = self.photosSourceHandle {
                HomeSourceTile(
                    source: item.source,
                    route: .photos,
                    control: photosTileControl(handle.source),
                    isOn: self.photosIsOn(handle.source)
                )
            }
            #endif
        case .folders:
            HomeSourceTile(
                source: item.source,
                route: .folders,
                control: foldersTileControl()
            )
        case .safari:
            HomeSourceTile(
                source: item.source,
                route: .safari,
                control: .none
            )
        case .watch:
            HomeSourceTile(
                source: item.source,
                route: .watch,
                control: .none
            )
        }
    }

    func quietFoldCard(rows: [HomeDeckItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if self.reduceMotion {
                    self.quietFoldExpanded.toggle()
                } else {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        self.quietFoldExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(Color.solSavedGreen)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(AppStrings.ios_home_quietfold_label(rows.count))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Image(systemName: self.quietFoldExpanded ? "chevron.up" : "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, ShellMetrics.surfacePadding)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(AppStrings.ios_home_quietfold_spoken(rows.count))
            .accessibilityValue(
                self.quietFoldExpanded
                    ? AppStrings.ios_home_quietfold_expanded()
                    : AppStrings.ios_home_quietfold_collapsed()
            )
            .accessibilityHint(
                self.quietFoldExpanded
                    ? AppStrings.ios_home_quietfold_hint_expanded()
                    : AppStrings.ios_home_quietfold_hint_collapsed()
            )
            .accessibilityIdentifier("dayHome.quietFold.toggle")

            if self.quietFoldExpanded {
                Divider()
                    .padding(.leading, ShellMetrics.surfacePadding)
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Divider()
                            .padding(.leading, ShellMetrics.surfacePadding + 36)
                    }
                    self.quietFoldRow(item)
                }
            }
        }
        .background(Color.deckSurface, in: ShellMetrics.cardShape)
        .overlay {
            ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dayHome.quietFold")
    }

    func quietFoldRow(_ item: HomeDeckItem) -> some View {
        let statusText = self.quietFoldStatusText(for: item)
        let glyphColor: Color = switch item.source.state {
        case .active, .enrolling: .solOrangeAdaptive
        case .paused, .checking, .off, .readyToSetUp: .secondary
        case .needsAttention: .attentionInk
        }
        let statusSitsBelow = self.dynamicTypeSize.isAccessibilitySize
        let status = Text(statusText)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(statusSitsBelow ? .leading : .trailing)
            .lineLimit(self.inSplitSidebar ? nil : 1)
        return Button {
            self.nav?.selectFromDeck(.source(item.route))
        } label: {
            HStack(spacing: 12) {
                Image(systemName: item.source.kind.glyph)
                    .font(.body.weight(.medium))
                    .foregroundStyle(glyphColor)
                    .symbolRenderingMode(.hierarchical)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)
                // The name fills the row itself, so a single long word keeps the room a
                // spacer would take and doesn't break in the middle at large text.
                VStack(alignment: .leading, spacing: 2) {
                    ShellTitle(item.source.displayName)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if statusSitsBelow { status }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !statusSitsBelow { status }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, ShellMetrics.surfacePadding)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(item.source.displayName)
        .accessibilityValue(statusText)
        .accessibilityIdentifier("dayHome.quietFold.row.\(item.source.id)")
    }

    func quietFoldStatusText(for item: HomeDeckItem) -> String {
        item.source.state.label
    }

#if DEBUG
    /// Optional UI-test override (`--ui-test-active-sources=none` or
    /// `--ui-test-active-sources=location,calendar,obsidian,folders:attention`)
    /// so simulator tests and screenshot runs can deterministically exercise Active-Only,
    /// `running quietly (N)`, and fault promotion regardless of state left behind by
    /// earlier UI tests in the same simulator run. Any source not named in the flag is
    /// normalized to `.off`.
    private static func applyingUITestActiveSourceOverrides(to items: [HomeDeckItem]) -> [HomeDeckItem] {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-test"),
              let raw = arguments.first(where: { $0.hasPrefix("--ui-test-active-sources=") })
        else { return items }
        let spec = String(raw.dropFirst("--ui-test-active-sources=".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var overrides: [String: SourceState] = [:]
        if spec != "none" {
            for token in spec.split(separator: ",") {
                let parts = token.split(separator: ":", maxSplits: 1)
                let id = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { continue }
                let stateWord = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : "active"
                let mapped: SourceState = switch stateWord {
                case "attention", "needsAttention": .needsAttention
                case "paused": .paused
                case "enrolling": .enrolling
                case "checking": .checking
                case "off": .off
                default: .active
                }
                overrides[id] = mapped
            }
        }
        return items.map { item in
            let overrideState = overrides[item.source.id] ?? .off
            let replaced = Source(
                id: item.source.id,
                displayName: item.source.displayName,
                kind: item.source.kind,
                state: overrideState,
                isJournalPaired: item.source.isJournalPaired,
                activeSubtext: item.source.activeSubtext,
                subtextOverride: overrideState == .needsAttention ? item.source.subtextOverride : nil,
                attention: overrideState == .needsAttention ? (item.source.attention ?? SourceAttention(message: SourceVocabulary.needsAttention)) : nil,
                pendingStatus: item.source.pendingStatus,
                showsSubtext: item.source.showsSubtext
            )
            return HomeDeckItem(route: item.route, source: replaced)
        }
    }
#endif

    /// The calendar tile's switch only pauses and resumes; it never asks for access.
    func calendarIsOn(_ source: any CalendarSourceControlling) -> Binding<Bool> {
        Binding(
            get: { CalendarSourceStatus(state: source.state).sourceState == .active },
            set: { isOn in
                Task { @MainActor in
                    await setCalendarTile(source, on: isOn)
                }
            }
        )
    }

    /// The screenshots tile's switch only pauses and resumes. Off and setup have no switch.
    func screenshotsIsOn(_ source: ScreenshotsSourceEngine) -> Binding<Bool> {
        Binding(
            get: { source.snapshot.view.sourceState == .active },
            set: { isOn in
                Task { @MainActor in
                    await setScreenshotsTile(source, on: isOn)
                }
            }
        )
    }

    #if SOLSTONE_PHOTOS_LIBRARY
    /// The photos tile's switch only pauses and resumes. Setup, off, and needs-attention have no switch.
    func photosIsOn(_ source: PhotosLibraryEngine) -> Binding<Bool> {
        Binding(
            get: { source.viewState().sourceState == .active },
            set: { isOn in
                Task { @MainActor in
                    await setPhotosTile(source, on: isOn)
                }
            }
        )
    }
    #endif

    /// The Obsidian tile's switch pauses and resumes; it never asks for access.
    func obsidianIsOn(_ source: any ObsidianEngineControlling) -> Binding<Bool> {
        Binding(
            get: { source.status.tileState == .active },
            set: { isOn in
                Task { @MainActor in
                    await setObsidianTile(source, on: isOn)
                }
            }
        )
    }

    var audioIsOn: Binding<Bool> {
        Binding(
            get: {
                switch sourceState(
                    for: self.observerManager.state,
                    paused: self.observerSourcePauseState.isPaused,
                    enrolled: self.observerManager.isEnrolled,
                    microphoneTaken: self.observerManager.microphoneTakenPause
                ) {
                case .active, .enrolling:
                    true
                case .off, .paused, .readyToSetUp, .checking, .needsAttention:
                    false
                }
            },
            set: { isOn in
                Task { @MainActor in
                    switch audioTileSwitchCommand(
                        requestedOn: isOn,
                        microphoneTaken: self.observerManager.microphoneTakenPause
                    ) {
                    case .start:
                        _ = await self.observerManager.startSession(mode: .meeting)
                    case .stop:
                        _ = await self.observerManager.stopSession()
                    case .ignore:
                        break
                    }
                }
            }
        )
    }

    var locationIsOn: Binding<Bool> {
        Binding(
            get: {
                switch self.locationManager.sourceState {
                case .active, .enrolling:
                    true
                case .off, .paused, .readyToSetUp, .checking, .needsAttention:
                    false
                }
            },
            set: { isOn in
                Task { @MainActor in
                    guard self.locationManager.incompleteChoice == nil else { return }
                    if isOn {
                        if self.locationManager.sourceState == .paused {
                            await self.locationManager.resume()
                        } else {
                            await self.locationManager.start(tier: .defaultTier)
                        }
                    } else {
                        await self.locationManager.pause()
                    }
                }
            }
        )
    }

    /// ReplayKit owns the actual start/stop decision. The switch mirrors the
    /// confirmed broadcast state; asking to change it opens Apple's sheet (with the
    /// primer the first time only) instead of optimistically claiming the change happened.
    var screencastIsOn: Binding<Bool> {
        Binding(
            get: { self.screencastIsActive },
            set: { requestedOn in
                guard requestedOn != self.screencastIsActive else { return }
                self.screencastStartRequest += 1
            }
        )
    }

    var screencastIsActive: Bool {
        if case .active = self.screencastManager.state {
            return true
        }
        return false
    }

    var hasPendingFolderFiles: Bool {
        (self.foldersSourceHandle?.source.waitingCount ?? 0) > 0
    }

    var keepsGlow: Bool {
        self.watchUploaderHolder.keepsGlow || self.garminWatchManager?.keptGlow.isEmpty == false
    }

    var backlogCount: WatchAwareBacklog {
        let totals = uploadTotals(
            mobileSegment: self.mobileSegmentTransferHolder,
            watch: self.watchUploaderHolder,
            share: self.shareTransferHolder,
            calendar: self.calendarTransferHolder,
            safari: self.safariSource,
            obsidian: self.obsidianTransferHolder,
            screenshotsPending: self.screenshotsSourceHandle?.source.waitingCount ?? 0,
            photosPending: self.photosWaitingCount,
            foldersPending: self.foldersSourceHandle?.source.displayWaitingCount ?? 0,
            glowPending: self.appConfig.glowSession?.pendingCount ?? 0
        )
        return WatchAwareBacklog(totals.pending, known: self.mobileSegmentTransferHolder.waitingIsKnown
            && self.safariSource?.waitingIsKnown != false)
    }

    private var photosWaitingCount: Int {
        #if SOLSTONE_PHOTOS_LIBRARY
        return self.photosSourceHandle?.source.outboxWaitingCount ?? 0
        #else
        return 0
        #endif
    }

    var importSummary: HomeImportSummary {
        HomeImportSummary.build(
            localReadyToReviewCount: self.shareTransferHolder.readyToReviewCount,
            localReviewExpiredCount: self.shareTransferHolder.reviewExpiredCount,
            localActiveItems: self.shareTransferHolder.liveActiveItems,
            catalogWaiting: self.appConfig.sourcesCatalog.catalog?.waiting,
            canUseCatalog: self.appConfig.isPaired && self.appConfig.journalSendConfirmed
        )
    }

    var statusPillState: HomeStatusPillState {
        HomeStatusPillState.resolve(
            isPaired: self.appConfig.isPaired,
            status: self.connectionSyncModel.status,
            hasBacklog: self.backlogCount.knownCount > 0,
            syncingLingers: self.connectionSyncModel.syncingLingers,
            isStalled: self.connectionStallMonitor.isStalled,
            asksToPairAgain: self.tunnelManager.state.asksToPairAgain,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
            importReadyToReviewCount: self.importSummary.statusPillReviewCount,
            importNeedsAttentionCount: self.shareTransferHolder.failedCount
        )
    }

    /// The room the bar leaves for the pill's words, after its margins, the shelf button, the window's
    /// own buttons and, beside the journal, the button that hides Home. A wider item is moved into the
    /// system's overflow menu, status and all, and it takes that button along.
    private var statusPillRoom: CGFloat {
        let width = self.deckColumnWidth > 0 ? self.deckColumnWidth : self.sideWidth
        let room = width - (self.inSplitSidebar ? 178 : 128) - max(0, self.windowCorner - 10)
        guard self.sideStrip > 0, !self.usesInContentGreeting else { return room }
        return min(room, HomeStatusPillLabel.room(besideGreetingIn: width, dynamicTypeSize: self.dynamicTypeSize))
    }

    private func statusPillMaxWidth(statusBelowTitle: Bool) -> CGFloat? {
        guard !statusBelowTitle, self.deckColumnWidth > 0 || self.sideWidth > 0 else { return nil }
        return self.statusPillRoom
    }

    /// At the largest text sizes, and when the bar can't show all of it on one line. The everyday
    /// statuses are weighed together, so that a sync that starts or ends doesn't move it, and the
    /// tiles with it.
    private var statusIsBelowTitle: Bool {
        if self.dynamicTypeSize.isAccessibilitySize { return true }
        guard self.deckColumnWidth > 0 || self.sideWidth > 0 else { return false }
        let room = self.statusPillRoom
        var labels = HomeStatusPillLabel.everyday(count: self.backlogCount.knownCount, known: self.backlogCount.isKnown) + [self.statusPillLabel]
        // These wait behind a sync or a lost connection, and show again when it ends.
        let reviews = self.importSummary.statusPillReviewCount
        if reviews > 0 { labels.append(HomeStatusPillLabel(state: .importsReadyToReview(reviews), backlog: .known(0))) }
        if self.appConfig.awaitingMarkConfirmation { labels.append(self.statusPillLabel(.awaitingMarkConfirmation)) }
        return !labels.allSatisfy {
            $0.fits(in: room, dynamicTypeSize: self.dynamicTypeSize, bold: self.legibilityWeight == .bold)
        }
    }

    private func isStatusRow(statusBelowTitle: Bool) -> Bool {
        statusBelowTitle && !self.dynamicTypeSize.isAccessibilitySize
    }

    private var statusPillLabel: HomeStatusPillLabel { self.statusPillLabel(self.statusPillState) }

    private func shownStatusLabel(statusBelowTitle: Bool) -> HomeStatusPillLabel {
        var label = self.statusPillLabel
        label.isOnSky = statusBelowTitle
        return label
    }

    private func statusPillLabel(_ state: HomeStatusPillState) -> HomeStatusPillLabel {
        HomeStatusPillLabel(state: state, backlog: self.backlogCount)
    }

    @ViewBuilder
    private func statusPillButton(statusBelowTitle: Bool, now: Date) -> some View {
        let button = Button(action: self.onOpenStatus) {
            WidthCap(width: self.statusPillMaxWidth(statusBelowTitle: statusBelowTitle)) {
                self.shownStatusLabel(statusBelowTitle: statusBelowTitle)
            }
                // A button centers its words, and these stand beside a dot.
                .multilineTextAlignment(self.inSplitSidebar || statusBelowTitle ? .leading : .center)
                // Under the greeting there is no bar item around it to take the tap.
                .frame(minHeight: self.isStatusRow(statusBelowTitle: statusBelowTitle) ? 44 : nil)
                .contentShape(Rectangle())
        }
        .tint(.primary)
        .matchedTransitionSource(id: HomeChromeID.status, in: self.homeChrome)
        .accessibilityIdentifier("dayHome.statusPill")

        if self.statusPillState == .stalled && self.backlogCount.isKnown {
            let label = self.backlogCount.knownCount > 0
                ? self.backlogCount.spokenCount
                : self.statusPillState.label(hasBacklog: false)
            button
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(self.statusPillAccessibilityValue(now: now))
        } else if self.statusPillState.leadsWithAction {
            button
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(self.statusPillState.accessibilityLabel(backlog: self.backlogCount))
                .accessibilityValue(self.statusPillState.accessibilityValue)
        } else {
            button
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(self.statusPillAccessibilityValue(now: now))
                .accessibilityAddTraits(.isButton)
        }
    }

    private var hidesHoistedChromeFromAccessibility: Bool {
        // The bars around the page are hosted outside it, so hiding the page doesn't reach them.
        self.isTuckedAway || self.shelfOpen || self.glowCurtain?.isFullyOpen == true
    }

    func statusPill(hidden: Bool, statusBelowTitle: Bool, now: Date) -> some View {
        Group {
#if DEBUG
            ZStack(alignment: .topLeading) {
                self.statusPillButton(statusBelowTitle: statusBelowTitle, now: now)
                UITestStateProbe(identifier: "dayHome.statusPill.state.\(self.statusPillState.uiTestStateName)")
            }
#else
            self.statusPillButton(statusBelowTitle: statusBelowTitle, now: now)
#endif
        }
        .accessibilityHidden(hidden)
    }

    func statusPillAccessibilityValue(now: Date) -> String {
        if self.statusPillState == .notPaired {
            if !self.backlogCount.isKnown && self.backlogCount.knownCount > 0 { return self.backlogCount.spokenCount }
            return LocalWaiting.title(self.backlogCount.knownCount, known: true)
        }
        if self.statusPillState == .stalled {
            let label = self.statusPillState.label(hasBacklog: self.backlogCount.knownCount > 0)
            if !self.backlogCount.isKnown && self.backlogCount.knownCount > 0 {
                return AppStrings.joinedComma([label, self.backlogCount.spokenCount])
            }
            return label
        }
        switch self.backlogCount {
        case .known(let count) where count > 0:
            if self.statusPillState == .syncing {
                return AppStrings.ios_home_syncingcount(count)
            }
            if self.statusPillState == .waiting {
                return AppStrings.ios_home_waitingtosynccount(count)
            }
            return AppStrings.joinedComma([self.statusPillState.label, AppStrings.ios_home_waitingtosynccount(count)])
        case .partiallyUnknown(let count) where count > 0:
            if self.statusPillState == .waiting { return self.backlogCount.spokenCount }
            return AppStrings.joinedComma([self.statusPillState.label, self.backlogCount.spokenCount])
        case .known, .partiallyUnknown:
            return self.statusPillState.label
        }
    }

    func journalPill(hidden: Bool) -> some View {
        Button {
            if self.journalState.opensJournal {
                self.onOpenJournal()
            } else {
                self.onOpenJournalSetup()
            }
        } label: {
            HStack(spacing: 8) {
                if self.journalState.opensJournal {
                    JournalMarkCompactChips(identity: self.journalIdentity)
                    JournalMarkInlineWords(words: self.journalIdentity.words)
                        .font(.subheadline.weight(.medium))
                } else {
                    Text(AppStrings.ios_onboarding_havejournal())
                        .font(.subheadline)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.glass)
        .tint(.primary)
        .controlSize(.regular)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityShowsLargeContentViewer()
        .accessibilityLabel(self.journalState.opensJournal
            ? self.journalIdentity.spokenValue
            : AppStrings.ios_onboarding_havejournal())
        .accessibilityFocused(self.$journalPillFocused)
        .accessibilityIdentifier(
            self.journalState.opensJournal ? "dayHome.openInJournal" : "dayHome.journalSetup"
        )
        .accessibilityHidden(hidden)
        // Same side margin as the deck's own tiles — a full-bleed glass bar read as
        // a rendering defect against everything else that keeps this inset.
        .padding(.horizontal, ShellMetrics.screenMargin)
    }

    /// The shelf control.
    ///
    /// ⚠ This was `ellipsis.circle`, which is the platform's word for *more actions* —
    /// it promises a popup menu of verbs. The shelf is not that: it is a panel of
    /// places. Three lines is the one glyph every owner already reads as "a panel of
    /// navigation lives behind this", and it is what the reference apps use. The
    /// contract deliberately leaves this glyph an open slot.
    func shelfButton(hidden: Bool) -> some View {
        Button {
            self.onOpenYourSolstone()
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 17, weight: .semibold))
        }
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel(SourceVocabulary.settingsTitle)
        .accessibilityIdentifier("dayHome.yourSolstoneEntry")
        .accessibilityHidden(hidden)
    }
}
