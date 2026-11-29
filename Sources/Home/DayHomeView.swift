// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import SwiftUI

nonisolated func greeting(forHour hour: Int) -> String {
    switch hour {
    case 5...11: return SourceVocabulary.greetingMorning
    case 12...16: return SourceVocabulary.greetingAfternoon
    default: return SourceVocabulary.greetingEvening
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
    case .offline, .connecting, .waitingForHome, .reconnecting, .unreachable:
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

    /// The deck never goes wider than this many columns, however much room there is.
    /// Past four, tiles stop reading as a set of things the owner owns and start
    /// reading as a toolbar.
    static let maximumColumns: Int = 4

    /// The column width at which two tiles first fit at the default text size.
    /// Derived, so it cannot drift from `tileMinimum`.
    static var twoColumnThreshold: CGFloat {
        2 * self.tileMinimum + self.tileSpacing + self.horizontalPadding
    }

    /// The band the deck column is pinned to in the split.
    ///
    /// `columnMinimum` is the upper bound on the collapse threshold: at this width
    /// and above, the split must not collapse. It is set so two tiles stay
    /// readable one Dynamic Type step above the default, which needs more room
    /// than `twoColumnThreshold` reserves at the default size.
    static let columnMinimum: CGFloat = 404
    static let columnIdeal: CGFloat = 412
    static let columnMaximum: CGFloat = 420

    /// The narrowest detail pane the split may leave beside the deck column: the
    /// content width of the narrowest iPhone. Below it the shell is the phone stack
    /// at full width. Size class alone is not enough: a foldable phone's inner
    /// display is regular width at 669 pt, which left a ~257 pt detail pane. The
    /// narrowest full-screen iPad (mini, 744 pt portrait) keeps its split.
    static let splitDetailMinimum: CGFloat = 320
}

/// How the deck lays out at one width and text size.
nonisolated struct DeckLayout: Equatable, Sendable {
    /// The scaled minimum width of one tile.
    let tileMinimum: CGFloat
    /// How many equal columns the deck draws: 1 when only one tile fits, 2 at every
    /// phone-portrait and pinned-column width, more on a wide deck up to
    /// `DeckMetrics.maximumColumns`.
    let columnCount: Int
}

private struct AppGroupSnapshotInputs: Equatable {
    let observerState: ObserverState
    let bundle: HomeSourceBundle
    let backlogCount: WatchAwareBacklog
    let backlogKnown: Bool
    let safariHasLoaded: Bool
    let pairing: AppGroupMirror.PairingSnapshot
    let microphonePermission: AppGroupMirror.MicrophonePermissionSnapshot
    let awaitingMarkConfirmation: Bool
    let journalGap: Bool
    let journalIdentityEpoch: Int
    let journalMark: JournalMark?
    let journalSendConfirmed: Bool
}

/// What the widgets show for the journal gap: the app's own notice, after its gate and window.
func widgetJournalGap(_ holder: MobileSegmentTransferHolder) -> Bool {
    holder.journalGapNotice.isShowing
}

func writeObserverWidgetSnapshot(
    mirror: AppGroupMirror,
    pairing: AppGroupMirror.PairingSnapshot,
    microphonePermission: AppGroupMirror.MicrophonePermissionSnapshot,
    session: AppGroupMirror.SessionState,
    sourceStates: [SourceKind: SourceState],
    backlogCount: Int,
    awaitingMarkConfirmation: Bool,
    journalGap: Bool,
    backlogKnown: Bool = true
) -> Result<Void, AppGroupMirror.StorageError> {
    mirror.updateSessionAndSources(
        pairing: pairing,
        microphonePermission: microphonePermission,
        session: session,
        sourceStates: sourceStates,
        backlogCount: backlogCount,
        awaitingMarkConfirmation: awaitingMarkConfirmation,
        journalGap: journalGap,
        backlogKnown: backlogKnown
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
nonisolated func deckLayout(
    columnWidth: CGFloat,
    dynamicTypeSize: DynamicTypeSize,
    spansFold: Bool = false
) -> DeckLayout {
    let minimum = DeckMetrics.tileMinimum * bodyTextScale(for: dynamicTypeSize)
    if dynamicTypeSize.isAccessibilitySize {
        return DeckLayout(tileMinimum: minimum, columnCount: 1)
    }
    let available = columnWidth - DeckMetrics.horizontalPadding
    // As many equal columns as the width honestly holds, capped. Two is the answer
    // at every phone-portrait and pinned-column width; a landscape phone is twice
    // that wide, and holding it to two there pushed the last tiles off a screen only
    // ~390 pt tall — the deck's whole job is to show every source at once.
    let fits = Int((available + DeckMetrics.tileSpacing) / (minimum + DeckMetrics.tileSpacing))
    var count = max(1, min(DeckMetrics.maximumColumns, fits))
    if spansFold && count > 1 && count % 2 == 1 {
        count -= 1
    }
    return DeckLayout(tileMinimum: minimum, columnCount: count)
}

/// Whether the split leaves a readable detail pane beside the deck column.
///
/// An unmeasured width (0, the first frame) counts as fitting, so a shell that has
/// not been measured yet keeps the size-class decision it always had.
nonisolated func splitFits(shellWidth: CGFloat) -> Bool {
    guard shellWidth > 0 else { return true }
    return shellWidth - DeckMetrics.columnIdeal >= DeckMetrics.splitDetailMinimum
}

/// Whether a split shell has to collapse rather than show a one-column deck.
///
/// The deck is never degenerated to one column inside a split: if the pinned
/// leading column cannot hold two tiles, the split collapses and the shell
/// behaves as compact. Evaluated at the pinned column, so it depends only on the
/// text size.
nonisolated func splitCollapses(dynamicTypeSize: DynamicTypeSize) -> Bool {
    deckLayout(
        columnWidth: DeckMetrics.columnIdeal,
        dynamicTypeSize: dynamicTypeSize
    ).columnCount < 2
}

func refreshNowPeriodically(update: @escaping () -> Void) async {
    while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled else {
            return
        }
        update()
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
    var inSplitSidebar: Bool = false

    @Environment(AppConfig.self) private var appConfig
    @Environment(AppGroupMirror.self) private var appGroupMirror
    @Environment(ConnectionStallMonitor.self) private var connectionStallMonitor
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AccessibilityFocusState private var journalPillFocused: Bool
    @AppStorage(UserSettings.hiddenHomeSourceIDsKey) private var hiddenHomeSourceIDsData = Data()
    /// The full width of the column the deck occupies, including the deck's own
    /// padding. Measured on the scroll view so the value cannot depend on which
    /// side of `.padding()` the geometry read sits.
    @State private var deckColumnWidth: CGFloat = 0
    /// A vertical fold runs through the deck. Inactive folds count: a flat inner
    /// display can be half-folded at any moment, and the grid must not jump then.
    @State private var deckSpansFold = false
    @State private var now = Date()
    @State private var screencastStartRequest = 0

    private var greetingText: String {
        greeting(forHour: Calendar.current.component(.hour, from: self.now))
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
        ScrollView {
            VStack(alignment: .leading, spacing: ShellMetrics.gutter) {
                if self.usesInContentGreeting {
                    Text(self.greetingText)
                        .font(ShellFont.largeTitle)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
                if self.dynamicTypeSize.isAccessibilitySize {
                    self.statusPill
                }
                self.deckGrid
            }
            .padding(ShellMetrics.screenMargin)
            .padding(.bottom, 8)
            // The deck is the container its tiles are concentric within. Without this
            // `ConcentricRectangle` has no container to derive from and every tile
            // renders as a hard-cornered rectangle, which is what shipped.
            .containerShape(.rect(cornerRadius: ShellMetrics.containerRadius))
        }
        // On the page, not the tile: a tile in the lazy grid can leave the screen
        // (a pushed source page) and take a sheet presented from it along.
        .screencastStartFlow(request: self.screencastStartRequest)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { self.deckColumnWidth = $0 }
        .onGeometryChange(for: Bool.self) { proxy in
            if #available(iOS 27.1, *) {
                return proxy.reservedRegions(kind: .division, options: .includeInactive)
                    .contains { $0.frame.height > $0.frame.width }
            }
            return false
        } action: { self.deckSpansFold = $0 }
        .accessibilityIdentifier("dayHome.surface")
        .safeAreaBar(edge: .bottom) {
            self.journalPill
                .frame(maxWidth: DeckMetrics.columnIdeal)
                .frame(maxWidth: .infinity)
        }
        .navigationTitle(self.usesInContentGreeting ? "" : self.greetingText)
        .navigationBarTitleDisplayMode(self.usesInContentGreeting ? .inline : .large)
        .toolbar {
            if !self.shelfOpen {
                ToolbarItem(placement: .topBarLeading) {
                    self.shelfButton
                }
            }
            if !self.dynamicTypeSize.isAccessibilitySize {
                ToolbarItem(placement: .topBarTrailing) {
                    self.statusPill
                }
            }
        }
        // Draw inside this native navigation content host. On iPad the deck and detail
        // each receive a clipped piece of the root host's one global SunArc scene.
        .background(SunArcContentBackground().ignoresSafeArea())
        .task { await refreshNowPeriodically { self.now = Date() } }
        .onChange(of: self.pendingJournalOpen?.dismissCount) { _, _ in
            if self.nav?.paneRoot == nil && (self.nav?.paneStack.isEmpty ?? true) {
                self.journalPillFocused = true
            }
        }
        .task(id: self.appGroupSnapshotInputs) {
            guard self.safariSource?.hasLoaded != false else { return }
            _ = writeObserverWidgetSnapshot(
                mirror: self.appGroupMirror,
                pairing: self.appGroupPairing,
                microphonePermission: self.appGroupMicrophonePermission,
                session: self.appGroupSessionState,
                sourceStates: self.appGroupSourceStates,
                backlogCount: self.backlogCount.knownCount,
                awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
                journalGap: widgetJournalGap(self.mobileSegmentTransferHolder),
                backlogKnown: self.safariSource?.waitingIsKnown != false
            )
        }
    }
}

private extension DayHomeView {
    var bundle: HomeSourceBundle {
        let watchLane = self.watchPipelineAssembly.lane
        let effectiveWatch = effectiveWatchSourceModel(
            watchLane: watchLane,
            appleWatchPaired: self.watchLink.isPaired,
            garminManager: self.garminWatchManager,
            isJournalPaired: self.appConfig.isPaired,
            waitingOnPhoneCount: self.watchUploaderHolder.pendingCount + self.watchUploaderHolder.failedCount,
            now: self.now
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

    var appGroupSnapshotInputs: AppGroupSnapshotInputs {
        AppGroupSnapshotInputs(
            observerState: self.observerManager.state,
            bundle: self.bundle,
            backlogCount: self.backlogCount,
            backlogKnown: self.safariSource?.waitingIsKnown != false,
            safariHasLoaded: self.safariSource?.hasLoaded != false,
            pairing: self.appGroupPairing,
            microphonePermission: self.appGroupMicrophonePermission,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
            journalGap: widgetJournalGap(self.mobileSegmentTransferHolder),
            journalIdentityEpoch: self.appConfig.journalIdentityEpoch,
            journalMark: self.journalMark,
            journalSendConfirmed: self.appConfig.journalSendConfirmed
        )
    }

    var watchPipelineAssembly: WatchPipelineAssembly {
        self.watchPipelineInputs.assembly(now: self.now)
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
        return AppGroupMirror.PairingSnapshot(
            journalName: name,
            isPaired: self.appConfig.isPaired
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
    var appGroupSourceStates: [SourceKind: SourceState] {
        let sources = [
            self.bundle.audio,
            self.bundle.location,
            self.bundle.screencast,
        ] + (self.bundle.watch.map { [$0] } ?? [])
        return Dictionary(uniqueKeysWithValues: sources.map { ($0.kind, $0.state) })
    }

    var layout: DeckLayout {
        deckLayout(
            columnWidth: self.deckColumnWidth,
            dynamicTypeSize: self.dynamicTypeSize,
            spansFold: self.deckSpansFold
        )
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

    var hiddenHomeSourceIDs: Set<String> {
        UserSettings.decodeHiddenHomeSourceIDs(self.hiddenHomeSourceIDsData)
    }

    func isOnHome(_ id: String) -> Bool {
        isHomeSourceVisible(id: id, hiddenIDs: self.hiddenHomeSourceIDs)
    }

    var deckGrid: some View {
        LazyVGrid(columns: self.gridColumns, spacing: 12) {
            if self.isOnHome(self.bundle.audio.id) {
                let audioPresentation = audioOwnerPresentation(
                    observerState: self.observerManager.state,
                    ownerPaused: self.observerSourcePauseState.isPaused,
                    enrolled: self.observerManager.isEnrolled,
                    microphoneTaken: self.observerManager.microphoneTakenPause
                )
                HomeSourceTile(
                    source: self.bundle.audio,
                    route: .audio,
                    control: .toggle,
                    isOn: self.audioIsOn,
                    switchDisabled: !audioPresentation.switchEnabled
                )
            }
            if self.isOnHome(self.bundle.location.id) {
                HomeSourceTile(
                    source: self.bundle.location,
                    route: .location,
                    control: .toggle,
                    isOn: self.locationIsOn
                )
            }
            if self.isOnHome(self.bundle.screencast.id) {
                HomeSourceTile(
                    source: self.bundle.screencast,
                    route: .screencast,
                    control: .toggle,
                    isOn: self.screencastIsOn
                )
            }
            if let handle = self.calendarSourceHandle {
                let calendar = makeCalendarSource(handle.source, isJournalPaired: self.appConfig.isPaired)
                if self.isOnHome(calendar.id) {
                    HomeSourceTile(
                        source: calendar,
                        route: .calendar,
                        control: calendarTileControl(CalendarSourceStatus(state: handle.source.state)),
                        isOn: self.calendarIsOn(handle.source),
                        otherDevices: calendar.offersRemoteSourceCard ? self.appConfig.sharedSources.others("calendar") : [],
                        now: self.now
                    )
                }
            }
            if let handle = self.obsidianSourceHandle {
                let obsidian = makeObsidianSource(handle.source, isJournalPaired: self.appConfig.isPaired)
                if self.isOnHome(obsidian.id) {
                    HomeSourceTile(
                        source: obsidian,
                        route: .obsidian,
                        control: obsidianTileControl(handle.source.status),
                        isOn: self.obsidianIsOn(handle.source),
                        otherDevices: obsidian.offersRemoteSourceCard && self.obsidianTransferHolder?.choosingVault != true ? self.appConfig.sharedSources.others("obsidian") : [],
                        now: self.now
                    )
                }
            }
            if let handle = self.screenshotsSourceHandle {
                let screenshots = makeScreenshotsSource(handle.source)
                if self.isOnHome(screenshots.id) {
                    HomeSourceTile(
                        source: screenshots,
                        route: .screenshots,
                        control: screenshotsTileControl(handle.source.snapshot.view),
                        isOn: self.screenshotsIsOn(handle.source)
                    )
                }
            }
            #if SOLSTONE_PHOTOS_LIBRARY
            if let handle = self.photosSourceHandle {
                let photos = makePhotosSource(handle.source)
                if self.isOnHome(photos.id) {
                    HomeSourceTile(
                        source: photos,
                        route: .photos,
                        control: photosTileControl(handle.source),
                        isOn: self.photosIsOn(handle.source)
                    )
                }
            }
            #endif
            if let handle = self.foldersSourceHandle {
                let folders = makeFoldersSource(handle.source)
                if self.isOnHome(folders.id) {
                    HomeSourceTile(
                        source: folders,
                        route: .folders,
                        control: foldersTileControl()
                    )
                }
            }
            if let safari = self.safariSource {
                let source = safariSourceModel(snapshot: safari.snapshot, extensionOn: safari.extensionOn,
                                               isJournalPaired: self.appConfig.isPaired, hasLoaded: safari.hasLoaded)
                if self.isOnHome(source.id) {
                    HomeSourceTile(
                        source: source,
                        route: .safari,
                        control: .none
                    )
                }
            }
            if let watch = self.bundle.watch, self.isOnHome(watch.id) {
                HomeSourceTile(
                    source: watch,
                    route: .watch,
                    control: .none
                )
            }
            HomeImportTile()
            HomeAddMoreTile(badgeVisible: self.sourcesBadgeVisible) {
                self.onOpenSources()
            }
        }
    }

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
                        self.observerSourcePauseState.isPaused = false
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

    var backlogCount: WatchAwareBacklog {
        let totals = uploadTotals(
            mobileSegment: self.mobileSegmentTransferHolder,
            watch: self.watchUploaderHolder,
            share: self.shareTransferHolder,
            calendar: self.calendarTransferHolder,
            safari: self.safariSource,
            obsidian: self.obsidianTransferHolder,
            foldersPending: self.foldersSourceHandle?.source.waitingCount ?? 0
        )
        // Import failures and awaiting-review items are NOT "waiting to sync".
        let waiting = totals.pending + max(0, totals.failed - self.shareTransferHolder.failedCount)
        return .known(waiting)
    }

    var statusPillState: HomeStatusPillState {
        HomeStatusPillState.resolve(
            isPaired: self.appConfig.isPaired,
            status: self.connectionSyncModel.status,
            hasBacklog: self.backlogCount.knownCount > 0 || self.connectionSyncModel.syncingLingers,
            isStalled: self.connectionStallMonitor.isStalled,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
            hasJournalGap: self.mobileSegmentTransferHolder.journalGapNotice.isShowing,
            importReadyToReviewCount: self.shareTransferHolder.readyToReviewCount + self.shareTransferHolder.reviewExpiredCount,
            importNeedsAttentionCount: self.shareTransferHolder.failedCount
        )
    }

    @ViewBuilder
    private var statusPillButton: some View {
        let button = Button(action: self.onOpenStatus) {
            HomeStatusPillLabel(state: self.statusPillState, backlog: self.backlogCount, countIsKnown: self.safariSource?.waitingIsKnown != false)
        }
        .tint(.primary)
        .matchedTransitionSource(id: HomeChromeID.status, in: self.homeChrome)
        .accessibilityIdentifier("dayHome.statusPill")
        .accessibilityValue(self.statusPillAccessibilityValue)

        if self.statusPillState == .stalled {
            let label = self.safariSource?.waitingIsKnown != false && self.backlogCount.knownCount > 0
                ? AppStrings.ios_presentation_dayhomeview_n2("\(self.backlogCount.knownCount)", "\(SourceVocabulary.waitingToSync)")
                : self.statusPillState.label(hasBacklog: false)
            button
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(self.statusPillAccessibilityValue)
        } else if self.statusPillState == .awaitingMarkConfirmation {
            button
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(self.statusPillState.accessibilityLabel(backlog: self.safariSource?.waitingIsKnown == false ? .known(0) : self.backlogCount))
                .accessibilityValue(self.statusPillState.accessibilityValue)
        } else {
            button
        }
    }

    var statusPill: some View {
#if DEBUG
        ZStack(alignment: .topLeading) {
            self.statusPillButton
            UITestStateProbe(identifier: "dayHome.statusPill.state.\(self.statusPillState.uiTestStateName)")
        }
#else
        self.statusPillButton
#endif
    }

    var statusPillAccessibilityValue: String {
        if self.safariSource?.waitingIsKnown == false { return self.statusPillState.label }
        if self.statusPillState == .stalled {
            return self.statusPillState.label(hasBacklog: self.backlogCount.knownCount > 0)
        }
        switch self.backlogCount {
        case .known(let count) where count > 0:
            return AppStrings.ios_presentation_dayhomeview_n4("\(self.statusPillState.label)", "\(count)", "\(SourceVocabulary.waitingToSync)")
        case .partiallyUnknown(let known, let asOf):
            let status = asOf.map {
                SourceVocabulary.watchStatusAsOf(
                    WatchPipelineReducer.relativeText(secondsAgo: max(0, self.now.timeIntervalSince($0)))
                )
            } ?? SourceVocabulary.watchStatusUnknownReason
            return AppStrings.ios_presentation_dayhomeview_n5("\(self.statusPillState.label)", "\(known)", "\(SourceVocabulary.waitingToSync)", "\(status)")
        case .known:
            return self.statusPillState.label
        }
    }

    var journalPill: some View {
        Button {
            if self.journalState.opensJournal {
                self.onOpenJournal()
            } else {
                self.onOpenJournalSetup()
            }
        } label: {
            HStack(spacing: 8) {
                JournalMarkCompactChips(identity: self.journalIdentity)
                JournalMarkInlineWords(words: self.journalIdentity.words)
                    .font(.subheadline.weight(.medium))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.glass)
        .tint(.primary)
        .controlSize(.regular)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityShowsLargeContentViewer()
        // Same side margin as the deck's own tiles — a full-bleed glass bar read as
        // a rendering defect against everything else that keeps this inset.
        .padding(.horizontal, ShellMetrics.screenMargin)
        .accessibilityLabel(self.journalIdentity.spokenValue)
        .accessibilityFocused(self.$journalPillFocused)
        .accessibilityIdentifier(
            self.journalState.opensJournal ? "dayHome.openInJournal" : "dayHome.journalSetup"
        )
    }

    /// The shelf control.
    ///
    /// ⚠ This was `ellipsis.circle`, which is the platform's word for *more actions* —
    /// it promises a popup menu of verbs. The shelf is not that: it is a panel of
    /// places. Three lines is the one glyph every owner already reads as "a panel of
    /// navigation lives behind this", and it is what the reference apps use. The
    /// contract deliberately leaves this glyph an open slot.
    var shelfButton: some View {
        Button {
            self.onOpenYourSolstone()
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 17, weight: .semibold))
        }
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel(SourceVocabulary.settingsTitle)
        .accessibilityIdentifier("dayHome.yourSolstoneEntry")
    }
}
