// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import os

private let mainTabLog = Logger(subsystem: "app.solstone.swift", category: "ui")

/// A write through the collapsed shell's path.
enum CollapsedPhonePathUpdate: Equatable {
    case ignore
    case select(ShellDestination?)
    case setStack([ShellDestination])
    case pinDefaultAndSetStack([ShellDestination])
}

/// What is on top of the journal. A choice on Home that replaces it counts as opening it anew.
private struct ShellTop: Equatable {
    let root: ShellDestination?
    let isOpen: Bool
}

struct RootShellView: View {
    @Environment(AppConfig.self) private var appConfig
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @Environment(ObserverManager.self) private var observerManager
    @Environment(LocationManager.self) private var locationManager
    @Environment(ScreencastManager.self) private var screencastManager
    @Environment(PendingNotificationRouteState.self) private var pendingRoute
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen
    @Environment(PendingGlowOpenState.self) private var pendingGlowOpen
    @Environment(PendingSocialJoinState.self) private var pendingSocialJoin
    @Environment(GarminWatchManager.self) private var garminWatchManager: GarminWatchManager?
    @Environment(PairFlowPresence.self) private var pairFlowPresence
    @Environment(PairFlowRouter.self) private var pairFlowRouter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(ShellNavModel.self) private var nav
    @Environment(ShellStatusContext.self) private var shellStatusContext
    @Environment(MobileSegmentTransferHolder.self) private var mobileSegmentTransferHolder
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder: WatchUploaderHolder?
    @Environment(CalendarTransferHolder.self) private var calendarTransferHolder: CalendarTransferHolder?
    @Environment(ObsidianTransferHolder.self) private var obsidianTransferHolder: ObsidianTransferHolder?
    @Environment(ScreenshotsSourceHandle.self) private var screenshotsSourceHandle: ScreenshotsSourceHandle?
    #if SOLSTONE_PHOTOS_LIBRARY
    @Environment(PhotosLibrarySourceHandle.self) private var photosSourceHandle: PhotosLibrarySourceHandle?
    #endif
    @Environment(FoldersSourceHandle.self) private var foldersSourceHandle: FoldersSourceHandle?
    @Environment(SafariSourceModel.self) private var safariSource: SafariSourceModel?
    @Environment(ShareTransferHolder.self) private var shareTransferHolder: ShareTransferHolder?
    @Environment(\.scenePhase) private var scenePhase
    @Namespace private var homeChrome
    @State private var showingJournalLives = false
    @State private var presentedPane: PresentedShellPane?
    @State private var pendingJournalHandoff: PhoneJournalSheetHandoff.PendingDestination?
    @State private var journalInitialPath: String = "/"
    @State private var journalSocialJoinRequest: PendingSocialJoinState.OpenRequest?
    @State private var journalOpenID = UUID()
    /// Where the journal is open after the invite it was opened with.
    @State private var settledInvite: (request: UUID, path: String)?
    @State private var deferredJournalOpenTask: Task<Void, Never>?
    /// Owned by the shell so moving the journal between the phone sheet and the split
    /// detail pane (on fold, unfold, or rotation) resumes on the same journal page.
    @State private var journalReconnectLocation = JournalWebReconnectLocation()
    /// This scene's journal page. It stays here, hidden, while the journal is closed.
    @State private var journalPageKeeper = JournalPageKeeper(keepsPages: true)
    /// Seeded from the store so the owner's own mark is on screen in the **first frame**,
    /// before any tunnel exists. See `JournalMarkStore` for why this is an absolute.
    @State private var journalMark: JournalMark? = RootShellView.storedJournalMark()
    @ObservationIgnored private let journalMarkStore = JournalMarkStore()
    @State private var statusPath: [ShellDestination] = []
    @State private var statusDetent: PresentationDetent = .medium
    /// Owned here so rotation does not drop the visit. It ends when the content hides or the scene leaves active.
    @State private var journalGapVisit = JournalGapVisit()
    @State private var showingSources = false
    @State private var noticeSceneID = ""
    @State private var isKeyScene = false
    @State private var appliedNoticeKey: String?
    @State private var appliedPresentSerial = -1
    @State private var noticeOpenAttempts: [String: Int] = [:]
    @State private var noticeLimitation: Limitation?
    @State private var presentedLimitationKey: String?
    @State private var preservingNoticeOnRecoveryDismiss = false
    @State private var programmaticNoticeDismiss = false
    /// The last tapped notice that brought a locked journal forward.
    @State private var unlockAskedSerial: Int?
    @State private var observerSourcePauseState = ObserverSourcePauseState()
    @State private var crossFadePreference = AccessibilityCrossFadePreference()
    @State private var glowCurtain = GlowCurtainCoordinator()
    @State private var phoneJournal = PhoneJournalController()
    @State private var phoneJournalKeyboard = WindowKeyboardObserver()
    @State private var phoneJournalPullBridge = JournalPagePullBridge()
    @State private var homeScrollBox = HomeScrollViewBox()
    @State private var homeJournalPillFrame: CGRect = .zero
    /// Measured rather than read from a `GeometryReader`: wrapping the whole shell in
    /// one disturbed layout and presentation across surfaces that have nothing to do
    /// with the shelf.
    @State private var shellWidth: CGFloat = 0
    /// The window as last measured, with `onGeometryChange` for the same reason as `shellWidth`.
    @State private var window = ShellWindow.beforeLayout()
    /// How the window is shared. Nil where one side has it. Only `reshape` writes this, so what
    /// moves from one shape to the other is arranged before either is drawn.
    @State private var sides = ShellSides.plan(
        window: .beforeLayout(),
        dynamicTypeSize: DynamicTypeSize(UIApplication.shared.preferredContentSizeCategory) ?? .large
    )
    @State private var returnFocus = ShellReturnFocus()
    @State private var lastImportReconcile: ContinuousClock.Instant?
    @AccessibilityFocusState private var topCloseFocused: Bool
    @AccessibilityFocusState private var showHomeFocused: Bool
#if DEBUG
    @State private var sunArcDebugOverride: SunArcBackgroundDebugOverride?
#endif

    private var prefersCrossFade: Bool { self.crossFadePreference.prefersCrossFadeTransitions }
    private var prefersJournalCrossFade: Bool { self.reduceMotion || self.prefersCrossFade }

    private var phoneJournalReturnTarget: PhoneJournalReturnTarget {
        self.presentedPane == nil && (self.nav.isTopParked || !self.nav.hasTop) ? .home : .underlay
    }

    private var phoneJournalIdentity: JournalIdentity {
        JournalIdentity.select(
            isPaired: self.appConfig.isPaired,
            sendConfirmed: self.appConfig.journalSendConfirmed,
            mark: self.journalMark
        )
    }

    private var phoneJournalUsesSunArcHeaderGround: Bool {
        self.appConfig.isPaired
            && self.appConfig.journalSendConfirmed
            && self.journalPageKeeper.loadState == .loaded
            && !self.journalPageKeeper.isCovered
            && !self.journalPageKeeper.admission.covered
    }

    private var isPhoneJournalSwipeUpAllowed: Bool {
        self.isPhoneShell
            && self.isPhoneShellAtRest
            && self.presentedPane == nil
            && !self.showingSources
            && !self.showingJournalLives
            && self.noticeLimitation == nil
            && !self.glowCurtain.isActive
            && !self.phoneJournal.isActive
            && !self.hasWebTile
            && !self.journalOpenBlockedByPairing
            && self.appConfig.isPaired
    }

    private var isPhoneJournalExternallyBlocked: Bool {
        self.hasWebTile
            || self.journalOpenBlockedByPairing
            || self.showingSources
            || self.showingJournalLives
            || self.noticeLimitation != nil
            || self.presentedPane == .status
    }

    /// Whether the shelf takes the whole window instead of being a drawer.
    ///
    /// A landscape phone has no room for a panel *and* a legible strip of shell, so the
    /// shelf covers everything — which also means there is no dimmed shell to tap, and
    /// the panel keeps an explicit close control in that case alone.
    private var shelfFillsWindow: Bool { self.verticalSizeClass == .compact }

    /// The shell with the shelf beside it.
    ///
    /// As a drawer the shelf **pushes**: the shell translates right by exactly the
    /// panel's width and carries a dimming scrim with it, so the owner watches their own
    /// content move aside and can see where tapping returns them.
    ///
    /// ⚠ **The previous build layered the panel over the shell and the shell was not
    /// there at all.** `shellBehindShelf` carried `.accessibilityChildren { EmptyView() }`,
    /// which removes a subtree from the RENDER tree and not merely the accessibility
    /// tree. Measured on a screenshot, the exposed strip was a flat, uniform
    /// `(194,194,194)` — 24% black over *white*, not over the cream deck. The trailing
    /// band was always meant to show the deck (`PaneHostUITests` AC2 says so in as many
    /// words); it never did.
    private var shellLayers: some View {
        let isOpen = self.presentedPane == .shelf
        let fillsWindow = self.shelfFillsWindow
        let panelWidth = fillsWindow
            ? self.shellWidth
            : ShelfMetrics.panelWidth(containerWidth: self.shellWidth)
        // ⚠ An owner who prefers cross-fade gets no translation at all: the shell stays
        // put and the panel fades in over it. Re-easing a slide is not a cross-fade.
        let pushes = isOpen && !fillsWindow && !self.prefersCrossFade

        return ZStack(alignment: .leading) {
            self.shellBehindShelf
                .environment(\.sunArcCovered, (isOpen && fillsWindow) || self.glowCurtain.isHomeHiddenOffscreen || self.phoneJournal.isSettledOpen)
                // The scrim rides ON the shell, so it translates with it.
                .overlay {
                    if isOpen && !fillsWindow {
                        Color.black
                            .opacity(ShelfMetrics.scrimOpacity)
                            .ignoresSafeArea()
                            .onTapGesture { self.presentedPane = nil }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityLabel(SourceVocabulary.shelfDismissLabel)
                            .transition(.opacity)
                    }
                }
                .offset(x: pushes ? panelWidth : 0)
                // Hide the entire underlying shell without animation once the full-screen phone
                // journal is settled open so VoiceOver cannot reach Home controls or navigation
                // bars behind it, and so Home returns immediately on frame 0 of a pull or close.
                .animation(nil) { $0.opacity(self.isPhoneShell && self.phoneJournal.isSettledOpen ? 0 : 1) }

            if isOpen {
                ShelfPane(
                    presentation: .phoneModal,
                    journalMark: self.journalMark,
                    onOpenJournal: {
                        self.presentedPane = nil
                        self.openJournal()
                    },
                    onDismiss: { self.presentedPane = nil }
                )
                .frame(width: fillsWindow ? nil : panelWidth)
                .frame(maxWidth: fillsWindow ? .infinity : nil)
                .transition(
                    self.prefersCrossFade ? .opacity : .move(edge: .leading)
                )
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { self.shellWidth = $0 }
        .animation(
            self.prefersCrossFade ? .easeInOut(duration: ShelfMetrics.openDuration)
                                  : .easeOut(duration: ShelfMetrics.openDuration),
            value: self.presentedPane
        )
        .containerShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task {
            await self.crossFadePreference.observe()
        }
    }

    /// The phone shell's presentations. Split from `body` for the same reason
    /// as `shellLayers`: one chain of this length does not type-check.
    private var shellWithSheets: some View {
        self.shellLayers
            .overlay {
                if self.isPhoneShell {
                    PhoneJournalOverlay(
                        controller: self.phoneJournal,
                        journalIdentity: self.phoneJournalIdentity,
                        usesSunArcHeaderGround: self.phoneJournalUsesSunArcHeaderGround,
                        isDeviceLockEnabled: self.journalPageKeeper.admission.enabled,
                        prefersCrossFade: self.prefersJournalCrossFade,
                        isExternallyBlocked: self.isPhoneJournalExternallyBlocked,
                        keyboard: self.phoneJournalKeyboard,
                        pullBridge: self.phoneJournalPullBridge,
                        onRequestClose: {
                            self.closePhoneJournal(fromUserAction: true, animated: true)
                        },
                        onRequestEscapeClose: {
                            guard !self.isPhoneJournalExternallyBlocked else { return }
                            self.phoneJournal.handleEscapeClose(prefersCrossFade: self.prefersJournalCrossFade)
                        }
                    ) {
                        InAppJournalView(
                            mark: self.journalMark,
                            presentation: .detail,
                            path: self.journalInitialPath,
                            socialJoinRequest: self.journalSocialJoinRequest,
                            openID: self.journalOpenID,
                            sharedReconnectLocation: self.journalReconnectLocation,
                            sharedPageKeeper: self.journalPageKeeper,
                            onInviteSettled: self.inviteSettled
                        )
                        .environment(\.dismissPhoneJournalHost, {
                            self.closePhoneJournal(fromUserAction: false, animated: false)
                        })
                    }
                }
            }
        .background {
            if self.isPhoneShell {
                PhoneJournalOpenGestureHost(
                    isAllowed: self.isPhoneJournalSwipeUpAllowed,
                    pillFrameInWindow: self.homeJournalPillFrame,
                    prefersCrossFade: self.prefersJournalCrossFade,
                    homeScrollBox: self.homeScrollBox,
                    controller: self.phoneJournal,
                    onCommitOpen: { self.openJournalFromHome() }
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .modifier(WebTileCoverHost())
        .modifier(KeptJournalPageGuard(keeper: self.journalPageKeeper))
        .background {
            InAppJournalView(
                sharedReconnectLocation: self.journalReconnectLocation,
                sharedPageKeeper: self.journalPageKeeper,
                preparation: JournalPreparation(isQuiet: self.isHomeQuiet)
            )
        }
        .sheet(isPresented: self.$showingSources, onDismiss: {
            self.resumePendingJournalHandoffIfNeeded()
        }) {
            SourcesView()
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: self.$showingJournalLives, onDismiss: {
            self.resumePendingJournalHandoffIfNeeded()
        }) {
            JournalLivesSheet(isPresented: self.$showingJournalLives)
        }
        .sheet(isPresented: self.isStatusPresented, onDismiss: {
            self.resumePendingJournalHandoffIfNeeded()
        }) {
            self.statusSheet
        }
    }

    private var sunArcShell: some View {
#if DEBUG
        SunArcBackgroundHost(
            palette: DeckSunArcPalette.value,
            presentationCoordinate: self.locationManager.sunArcPresentationCoordinate,
            debugOverride: self.sunArcDebugOverride,
            rootCovered: (self.presentedPane == .shelf && self.shelfFillsWindow) || self.glowCurtain.isHomeHiddenOffscreen || self.phoneJournal.isSettledOpen
        ) {
            self.shellWithSheets
        }
#else
        SunArcBackgroundHost(
            palette: DeckSunArcPalette.value,
            presentationCoordinate: self.locationManager.sunArcPresentationCoordinate,
            rootCovered: (self.presentedPane == .shelf && self.shelfFillsWindow) || self.glowCurtain.isHomeHiddenOffscreen || self.phoneJournal.isSettledOpen
        ) {
            self.shellWithSheets
        }
#endif
    }

    var body: some View {
        self.sunArcShell
        .modifier(DeviceMigrationInitialPrompt(
            presentationBlocked: self.pendingJournalOpen.request != nil
                || self.pendingSocialJoin.pendingOpen != nil
                || self.phoneJournal.isActive
                || self.pendingGlowOpen.request != nil
                || self.pendingGlowOpen.isCoverPresented
                || self.glowCurtain.isActive
        ))
        .modifier(GlowCoverHost(
            isKeyScene: self.isKeyScene,
            pairingBlocked: self.journalOpenBlockedByPairing,
            hasBlockingPresentation: self.hasBlockingPresentationForGlow,
            dismissBlockingPresentations: { self.dismissBlockingPresentationsForGlow() },
            dismissShelfIfOpen: {
                if self.presentedPane == .shelf {
                    self.presentedPane = nil
                }
            },
            curtain: self.glowCurtain,
            isShelfOpen: self.presentedPane == .shelf,
            isPullAllowedInShell: self.isPhoneShellAtRest || !self.isPhoneShell,
            prefersCrossFade: self.reduceMotion || self.prefersCrossFade
        ))
        // Injected here, above every sheet and presentation the shell declares, so a
        // source screen opened from inside one of them finds it too. Injected lower,
        // the status sheet's audio screen could not find it and the app stopped.
        .modifier(SharedSourceLifecycle())
        .modifier(WebTileShellHooks(
            nav: self.nav,
            install: { self.installWebTileHooks() },
            shown: { self.showWebTile() },
            lastUsed: { self.applyPendingJournalOpenIfNeeded() }
        ))
        .modifier(UnpairedDefaultPaneObserver(
            isPaired: self.appConfig.isPaired,
            hasWaitingMemories: self.unpairedHasWaitingMemories,
            paneRootIsNil: self.nav.paneRoot == nil,
            paneStackIsEmpty: self.nav.paneStack.isEmpty,
            pairFlowPresent: self.journalOpenBlockedByPairing,
            hasActiveSetupModal: self.nav.hasActiveSetupModal,
            onUpdate: { isPaired, hasWaiting, pairFlowPresent in
                self.nav.updateUnpairedWaitingDefault(
                    isPaired: isPaired,
                    hasWaitingMemories: hasWaiting,
                    pairFlowPresent: pairFlowPresent
                )
            }
        ))
        .environment(self.observerSourcePauseState)
        .environment(self.journalGapVisit)
        .environment(\.openJournalSetupAction, { self.openJournalSetup() })
        .onGeometryChange(for: ShellWindow.self) { proxy in
            ShellWindow(proxy)
        } action: { window in
            self.window = window
            self.reshape()
        }
        .task(id: self.appConfig.deviceID) {
            await self.refreshJournalMark()
        }
        .onChange(of: self.appConfig.deviceID) { priorInstanceID, currentInstanceID in
            self.journalChanged(from: priorInstanceID, to: currentInstanceID)
        }
        .background {
            NoticeSceneAnchor(active: self.scenePhase == .active) { id, present, isKey in
                self.isKeyScene = present && isKey
                if present {
                    WebTileOpener.shared.place(self.nav, inScene: id)
                    self.noticeSceneID = id
                    self.pendingRoute.reportShell(id: id, active: self.scenePhase == .active, key: isKey)
                } else {
                    if self.noticeSceneID == id { self.noticeSceneID = "" }
                    self.pendingRoute.dropScene(id: id)
                }
            }
        }
        .environment(\.noticeSceneID, self.noticeSceneID)
        .onAppear {
            self.configurePhoneJournalCallbacks()
            self.nav.openPhoneJournalFromShortcut = { self.openJournalFromHome() }
            self.nav.arrange(twoSides: !self.isPhoneShell, isPaired: self.appConfig.isPaired)
            if let route = self.pendingRoute.route {
                self.apply(route)
            }
            self.refreshNoticePairing()
            self.openPendingNotice()
            self.syncNoticeLimitation()
            self.applyPendingJournalOpenIfNeeded()
            if !self.tunnelManager.state.isConnected {
                mainTabLog.info("showing disconnected shell state")
            }
            self.applyDebugSeeds()
            Task { await self.captureJournalGapIfVisible() }
        }
        .onChange(of: self.journalGapSurfaceVisible) { _, isVisible in
            if isVisible {
                Task { await self.captureJournalGapIfVisible() }
            } else {
                self.journalGapVisit.end()
            }
        }
        .onChange(of: self.dynamicTypeSize) { _, _ in self.reshape() }
        .onChange(of: ShellTop(root: self.nav.paneRoot, isOpen: self.nav.hasTop)) { _, top in
            self.topChanged(isOpen: top.isOpen)
        }
        .onChange(of: self.nav.homeHidden) { _, isHidden in if isHidden { self.showHomeFocused = true } }
        .onChange(of: self.scenePhase) { _, phase in
            if phase != .active {
                self.phoneJournal.settleForInterruption()
            }
            // The window may have changed while the app was away.
            self.reshape()
            guard phase == .active else {
                self.journalGapVisit.background()
                return
            }
            self.noticeOpenAttempts = [:]
            self.refreshNoticePairing()
            self.pendingRoute.recheckHeldOpen()
            self.openPendingNotice()
            Task { await self.beginJournalGapVisit() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            self.phoneJournal.settleForInterruption()
        }
        .task(id: self.scenePhase) {
            await self.recomputeJournalGapAtDayBoundary()
        }
        .onChange(of: self.tunnelManager.state.isConnected) { wasConnected, isConnected in
            if !wasConnected && isConnected {
                self.shellStatusContext.connectedSince = Date()
                if let route = self.pendingRoute.route {
                    self.apply(route)
                }
                self.pendingRoute.recheckHeldOpen()
            } else if !isConnected {
                mainTabLog.info("showing disconnected shell state")
            }
        }
        .onChange(of: self.pendingRoute.route) { _, route in
            if let route {
                self.apply(route)
            }
        }
        .onChange(of: self.pendingRoute.noticeRevision) { _, _ in
            self.openPendingNotice()
            self.syncNoticeLimitation()
        }
        .onChange(of: self.serialWaitingForUnlock, initial: true) { _, serial in
            guard let serial, serial != self.unlockAskedSerial else { return }
            self.unlockAskedSerial = serial
            self.nav.goToJournal()
        }
        .onChange(of: self.appConfig.isPaired) { _, isPaired in
            self.nav.arrange(twoSides: !self.isPhoneShell, isPaired: isPaired)
            // A journal at rest never closes, so what it was last opened at ends with its pairing.
            self.journalInitialPath = "/"
            self.journalSocialJoinRequest = nil
            // What waits out of sight was opened over the other journal, or over none.
            if self.nav.isTopParked { self.nav.selectFromDeck(nil) }
            self.dropNoticeIfPairingChanged()
        }
        .onChange(of: self.appConfig.journalSendConfirmed) { _, confirmed in
            self.nav.retirePairFlowOnPairing(
                isPaired: self.appConfig.isPaired,
                journalSendConfirmed: confirmed
            )
        }
        .onChange(of: self.appConfig.journalIdentityEpoch) { _, _ in
            self.dropNoticeIfPairingChanged()
            self.mobileSegmentTransferHolder.refreshJournalGap()
        }
        .task(id: self.noticeProbeToken) {
            await self.resolveNoticeIfNeeded()
        }
        .sheet(
            isPresented: Binding(
                get: { self.noticeLimitation != nil },
                set: { presented in
                    guard !presented else { return }
                    self.noticeLimitation = nil
                }
            ),
            onDismiss: {
                let preserve = self.preservingNoticeOnRecoveryDismiss
                let programmatic = self.programmaticNoticeDismiss
                self.preservingNoticeOnRecoveryDismiss = false
                self.programmaticNoticeDismiss = false
                switch NoticeRecoveryDismissPolicy.evaluate(
                    hasPendingHandoff: self.pendingJournalHandoff != nil,
                    preserveAndRecheck: preserve,
                    programmaticSync: programmatic
                ) {
                case .resumeHandoff:
                    self.resumePendingJournalHandoffIfNeeded()
                case .preserveAndRecheck:
                    let held = self.pendingRoute.notice?.shownLimitation
                    if held == .offline || held == .locked || held == .denied {
                        self.pendingRoute.recheckHeldOpen()
                    }
                case .preserveQuietly:
                    break
                case .retirePending:
                    self.pendingRoute.dismissRecovery()
                }
            }
        ) {
            if let limitation = self.noticeLimitation {
                NoticeRecoverySheet(
                    title: self.pendingRoute.notice?.displayTitle,
                    limitation: limitation,
                    hasDestination: NoticeRecovery.hasDestination(self.pendingRoute.notice?.open),
                    onRetry: { self.retryPresentedNotice() },
                    onHistory: { Task { await self.openHistoryFromRecovery() } },
                    onConnection: {
                        if self.isPhoneShell {
                            self.pendingJournalHandoff = .status
                            self.noticeLimitation = nil
                        } else {
                            self.pendingJournalHandoff = nil
                            self.preservingNoticeOnRecoveryDismiss = true
                            self.noticeLimitation = nil
                            self.openStatus()
                        }
                    },
                    onBack: {
                        self.pendingJournalHandoff = nil
                        self.preservingNoticeOnRecoveryDismiss = false
                        self.programmaticNoticeDismiss = false
                        self.noticeLimitation = nil
                    }
                )
            }
        }
        .onChange(of: self.pendingJournalOpen.request) { _, _ in
            self.applyPendingJournalOpenIfNeeded()
        }
        .onChange(of: self.pendingSocialJoin.pendingOpen) { _, _ in
            self.applyPendingJournalOpenIfNeeded()
        }
        .onChange(of: self.garminWatchManager?.pendingOpenWatchPage ?? false, initial: true) { _, pending in
            guard pending, self.garminWatchManager?.consumePendingWatchPageOpen() == true else { return }
            self.showingSources = false
            self.showingJournalLives = false
            self.presentedPane = nil
            self.closePhoneJournal(fromUserAction: false, animated: false)
            self.nav.selectFromDeck(.source(.watch))
        }
        .onChange(of: self.journalOpenBlockedByPairing) { _, _ in
            self.applyPendingJournalOpenIfNeeded()
        }
        .onChange(of: self.statusPath.count) { _, count in
            self.statusDetent = count > 0 ? .large : .medium
        }
        .onChange(of: self.presentedPane) { _, pane in
            if pane != .status {
                self.statusPath = []
                self.statusDetent = .medium
            }
        }
        .onChange(of: self.nav.paneStack.contains(.journal)) { wasPushed, isPushed in
            // Going back from a journal that a page opened closes it as well.
            if wasPushed, !isPushed, !self.phoneJournal.isOpen, !self.isJournalMounted {
                self.journalWasClosed()
            }
        }
        .onChange(of: self.nav.paneRoot) { previous, next in
            if previous == .journal && next != .journal && !self.phoneJournal.isOpen && !self.isJournalMounted {
                self.journalWasClosed()
                self.pendingJournalOpen.noteDismissal()
            }
        }
    }

    private func configurePhoneJournalCallbacks() {
        self.phoneJournal.isLayerOpenNow = { [weak keeper = self.journalPageKeeper] in
            keeper?.isPageLayerOpen ?? false
        }
        self.phoneJournal.onTryCloseOpenLayer = { [weak keeper = self.journalPageKeeper] in
            guard let keeper else { return .timedOutOrUnavailable }
            return await keeper.tryCloseOpenPageLayer()
        }
        self.phoneJournal.onWillBeginAnimatedClose = { target, fromUserAction in
            if !self.isJournalMounted {
                self.journalPageKeeper.journalClosed()
            }
            // Start Glow's quiet as soon as the close begins so a quick second pull during the
            // falling slide cannot open Glow above the falling edge.
            if fromUserAction, target == .home {
                self.glowCurtain.suppressPull(for: PhoneJournalGestureMath.glowCooldownDuration)
            }
        }
        self.phoneJournal.onDidCompleteClose = { target, fromUserAction in
            if !self.isJournalMounted {
                self.journalPageKeeper.finishVisiblePhoneClose()
                self.journalWasClosed()
                self.pendingJournalOpen.noteDismissal()
            }
            if fromUserAction, target == .home {
                self.glowCurtain.suppressPull(for: PhoneJournalGestureMath.glowCooldownDuration)
            }
            if self.pendingJournalHandoff != nil {
                Task { @MainActor in
                    self.resumePendingJournalHandoffIfNeeded()
                }
            }
        }
    }

    private func closePhoneJournal(fromUserAction: Bool, animated: Bool) {
        self.phoneJournal.commitClose(
            fromUserAction: fromUserAction,
            prefersCrossFade: self.prefersJournalCrossFade,
            animated: animated
        )
    }

    private func journalWasClosed() {
        self.journalPageKeeper.journalClosed()
        self.journalInitialPath = "/"
        self.journalSocialJoinRequest = nil
        self.journalReconnectLocation.reset()
        self.reconcileImportsAfterJournalClose()
    }

    /// The shell, with the deck taken out of the accessibility tree while the
    /// shelf is open.
    ///
    /// 🔴 **This carried `.accessibilityChildren { EmptyView() }` until 2026-09-01, and
    /// that modifier removed the shell from the RENDER tree, not just the accessibility
    /// tree.** So the whole time the shelf was open there was nothing behind it — the
    /// exposed strip beside the panel was the window's own white, dimmed by the scrim,
    /// which is why it read as a dead grey slab rather than as the owner's day.
    /// Measured before: a flat `(194,194,194)` = 24% black over white. After: the deck's
    /// cream `(252,243,228)` and its tile surface, correctly dimmed.
    /// ⛔ Do not reintroduce it — `.accessibilityHidden(true)` alone takes the subtree
    /// out of the accessibility tree, which is all that was wanted.
    @ViewBuilder
    private var shellBehindShelf: some View {
        if self.presentedPane == .shelf {
            self.splitShell
                // ⛔ NOT `.accessibilityChildren { EmptyView() }` — that is what used to
                // be here, and it removes the subtree from the RENDER tree too, which is
                // why nothing was ever behind the drawer. `children: .ignore` collapses
                // the shell to one element and `accessibilityHidden` hides that element,
                // with no effect on what is drawn.
                .accessibilityElement(children: .ignore)
                .accessibilityHidden(true)
                // ⚠ Neither reaches the shell's TOOLBAR: SwiftUI hoists toolbar content
                // out of the subtree and into the navigation bar, so the deck's own
                // shelf control stayed reachable behind the open drawer — by VoiceOver,
                // and by a UI test's `navigationBars.buttons.firstMatch`, which tapped it
                // and closed the drawer instead of going back. The scrim blocks touches;
                // it cannot block the accessibility tree.
                .toolbar(.hidden, for: .navigationBar)
        } else {
            self.splitShell
        }
    }

    /// The shell.
    ///
    /// Home and the right side share the window where it has room for both. Otherwise one of them
    /// has it, in the phone's single stack. Both shapes read the same two channels, so neither the
    /// pane root nor the pane stack is disturbed by crossing between them.
    /// Type-erased deliberately. The two shapes are large, unrelated view types,
    /// and carrying both through every modifier in `body` is what the type-checker
    /// gives up on. Crossing between them is a genuine shell change, so a fresh
    /// identity here is right rather than merely tolerable.
    private var splitShell: AnyView {
        guard let sides = self.sides else {
            // A tile that waits out of sight closes when its lock is due, as it would on screen.
            let hasTileWaiting = self.nav.isTopParked && self.hasWebTile && self.nav.hasPresentedTile
            return AnyView(self.phoneStack.modifier(WebTileLockWatch(isOn: hasTileWaiting)))
        }
        return AnyView(self.twoSides(sides))
    }

    /// One side at a time, as on a phone. The deck is never degenerated to one column beside the
    /// journal: at a text size that needs that, the window has one side.
    private var isPhoneShell: Bool { self.sides == nil }

    /// Nothing is open over Home, so work the owner didn't ask for can't get in their way.
    private var isHomeQuiet: Bool {
        self.presentedPane == nil && !self.phoneJournal.isActive && !self.showingSources && !self.showingJournalLives && self.noticeLimitation == nil
            && !self.isJournalMounted && !self.glowCurtain.isOpen && self.pairFlowRouter.request == nil
            && !self.hasWebTile
    }

    /// The open web tile is in this window.
    private var hasWebTile: Bool { WebTileOpener.shared.isShowing(in: self.nav) }

    /// The journal has a pane, whether or not something is on top of it.
    private var isJournalMounted: Bool {
        self.nav.journalRests || self.nav.paneRoot == .journal || self.nav.paneStack.contains(.journal)
    }

    private var isJournalShowing: Bool {
        if self.nav.journalRests { return !self.nav.hasTop }
        return self.phoneJournal.isOpen || self.isJournalMounted
    }

    // MARK: - From one shape to the other

    /// Settles how the window is shared, after its size or the text size changed.
    private func reshape() {
        let next = ShellSides.settled(
            from: self.sides, window: self.window, dynamicTypeSize: self.dynamicTypeSize, scenePhase: self.scenePhase
        )
        guard next != self.sides else { return }
        self.phoneJournal.settleForReshape()
        if (self.sides == nil) != (next == nil) {
            self.endSettledInvite()
            if self.hasWebTile { WebTileOpener.shared.beginMove() }
            if next == nil { self.keepOneSide() } else { self.returnToTwoSides() }
            // Behind Home or another page it is put away, as when it closes on a phone.
            if next != nil || self.phoneJournal.isOpen {
                self.journalPageKeeper.beginMove()
            } else {
                self.journalPageKeeper.breakMove()
            }
        }
        self.sides = next
        if next != nil { self.takeTileFromCover() }
    }

    /// A full-screen tile goes on top of the journal once there is room, with a record it opened.
    /// In a cover it would go with the sheet that presented it.
    private func takeTileFromCover() {
        let opener = WebTileOpener.shared
        guard self.hasWebTile, opener.coverAnchor != nil else { return }
        let record = opener.record
        opener.record = nil
        self.showWebTile()
        if let record { self.nav.paneStack.append(.journalRecord(record.journalPath)) }
    }

    /// The side the owner touched last stays. The rest waits as it was, for room to come back.
    private func keepOneSide() {
        let side = self.nav.keepOneSide()
        let rested = self.nav.journalRests
        self.nav.arrange(twoSides: false, isPaired: self.appConfig.isPaired)
        guard side == .right else {
            if rested { self.reconcileImportsAfterJournalClose() }
            return
        }
        // Two presentations can't come up at once, so another one that is up leaves Home behind it.
        let isBusy = self.noticeLimitation != nil || self.pairFlowRouter.request != nil || self.glowCurtain.isOpen
        let root = self.nav.resolvedPaneRoot(isPaired: self.appConfig.isPaired)
        switch OneSideAlone.right(
            journalRested: rested, hasTop: self.nav.hasTop, root: root,
            hasPushedPages: !self.nav.paneStack.isEmpty, isBusy: isBusy
        ) {
        case .home:
            break
        case .journal:
            self.phoneJournal.open(
                returnTarget: .home,
                prefersCrossFade: self.prefersJournalCrossFade,
                animated: false
            )
        case .status:
            self.nav.selectFromDeck(nil)
            self.presentedPane = .status
        case .page:
            if self.nav.hasTop {
                self.nav.adoptDefaultRoot(isPaired: self.appConfig.isPaired)
            } else {
                self.nav.selectFromDeck(root)
            }
        }
    }

    /// Home and the right side are together again, with what the owner had open back on the right.
    private func returnToTwoSides() {
        let isPaired = self.appConfig.isPaired
        let presented = Self.phonePresentationToSplitRoot(
            presentedPane: self.presentedPane,
            showingSources: self.showingSources,
            showingJournalLives: self.showingJournalLives,
            isPhoneJournalOpen: self.phoneJournal.isOpen
        )
        let wasRight = presented != nil || (self.nav.hasTop && !self.nav.isTopParked)
        self.nav.promotePairFlowRootForSplit()
        self.nav.arrange(twoSides: true, isPaired: isPaired)
        if presented == .journal, isPaired {
            self.nav.goToJournal()
        } else if let presented {
            let pushed = presented == .status ? self.statusPath : []
            self.nav.selectFromDeck(presented)
            self.nav.paneStack = pushed
        }
        // Nothing was chosen if this is where the right side rests anyway.
        self.nav.restAgain(on: ShellNavModel.defaultPane(
            isPaired: isPaired, hasWaitingMemories: self.unpairedHasWaitingMemories
        ))
        self.phoneJournal.resetForTwoSides()
        self.presentedPane = nil
        self.showingSources = false
        self.showingJournalLives = false
        self.nav.returnToTwoSides(from: wasRight || self.nav.homeHidden ? .right : .home)
    }

    /// The assistive focus goes into what opens on top of the journal, and back to where it came
    /// from when that closes. Text being typed underneath would go on getting the keys.
    private func topChanged(isOpen: Bool) {
        guard self.nav.hasTwoSides else { return }
        if isOpen {
            self.returnFocus.remember(in: self.nav)
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            self.topCloseFocused = true
        } else {
            self.returnFocus.restore(in: self.nav)
        }
    }

    private func sideTouched(_ side: ShellSide) {
        guard side != self.nav.lastTouched else { return }
        self.nav.touched(side)
        // The journal never closes here, so its imports are looked at when the owner leaves it.
        guard side == .home, self.nav.journalRests else { return }
        if let last = self.lastImportReconcile, last.duration(to: .now) < .seconds(30) { return }
        self.lastImportReconcile = .now
        self.reconcileImportsAfterJournalClose()
    }

    /// Maps an open phone-only presentation onto the split shell's pane root when
    /// the window widens from the phone stack into the two-column split (for example,
    /// unfolding or rotating a foldable display into landscape).
    static func phonePresentationToSplitRoot(
        presentedPane: PresentedShellPane?,
        showingSources: Bool,
        showingJournalLives: Bool,
        isPhoneJournalOpen: Bool = false
    ) -> ShellDestination? {
        if isPhoneJournalOpen {
            return .journal
        }
        if let presentedPane {
            switch presentedPane {
            case .journal: return .journal
            case .status: return .status
            case .shelf: return .shelf
            }
        }
        if showingSources { return .addMore }
        if showingJournalLives { return .journalSetup }
        return nil
    }

    // MARK: - Two sides

    /// Home on the left, the right side with the rest.
    ///
    /// ⛔ Not a `NavigationSplitView`: below about 800 points that one slides its first column over
    /// the second, and Home never covers the journal.
    private func twoSides(_ sides: ShellSides) -> some View {
        let isHidden = self.nav.homeHidden
        // The row starts inside the leading safe area. A crease is measured from the window's edge.
        let home = max(0, sides.home - self.window.leadingInset)
        return HStack(spacing: 0) {
            self.homeSide
                .frame(width: home)
                // It keeps its width and its state while it is away, past the window's edge.
                // ⛔ No clip: a clipped side no longer counts as being in the window's corner, and its
                // bar then goes under the window's own buttons.
                .frame(width: isHidden ? 0 : home, alignment: .trailing)
                .opacity(isHidden ? 0 : 1)
                .allowsHitTesting(!isHidden)
                .accessibilityHidden(isHidden)
                .accessibilitySortPriority(1)
            // Home's own ground. The window's lies under it, and is drawn a little differently.
            Color.clear
                .frame(width: isHidden ? 0 : sides.gap)
                .background(SunArcContentBackground().ignoresSafeArea())
                .accessibilityHidden(true)
            self.rightSide
                .environment(\.isOnRightSide, true)
                // A window that shrinks is laid out once in its old shape. What Home leaves then can
                // be a sliver, and the journal would be drawn that narrow on its way to one side.
                .frame(
                    minWidth: isHidden ? 0 : max(0, sides.right - self.window.trailingInset),
                    maxWidth: .infinity, maxHeight: .infinity
                )
                .overlay(alignment: .leading) {
                    // On a crease the gap already parts the two.
                    if !isHidden, sides.gap == 0 {
                        Color.journalHairline
                            .frame(width: 1)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
        // No wider than the window, whatever is in it: the window is measured from here.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .animation(self.reduceMotion || self.prefersCrossFade ? nil : .easeOut(duration: ShelfMetrics.openDuration), value: isHidden)
        // The pages in here were drawn for a window this wide, whatever class one side alone has.
        .environment(\.horizontalSizeClass, .regular)
        .background {
            SideTouchReader(boundary: isHidden ? 0 : home + sides.gap / 2) { self.sideTouched($0) }
                .accessibilityHidden(true)
        }
#if DEBUG
        .overlay(alignment: .topLeading) {
            if self.showsColumnVisibilityProbe {
                Text("")
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier(self.columnVisibilityProbeIdentifier)
                    .id(self.columnVisibilityProbeIdentifier)
            }
        }
#endif
    }

    private var homeSide: some View {
        NavigationStack {
            self.deckColumn
                .accessibilityHidden(self.nav.homeHidden || self.glowCurtain.isFullyOpen)
                // Words being typed on the right are no reason to move Home. Inside the stack,
                // because it hosts its content on its own.
                .ignoresSafeArea(.keyboard)
        }
    }

    /// The resting journal, and above it whatever the owner has opened. With no journal paired
    /// there is only the second.
    private var rightSide: some View {
        // The first pass comes before the model is told that a journal rests here.
        let isJournalComing = self.appConfig.isPaired && !self.nav.hasTwoSides && !self.nav.hasTop
        let top = isJournalComing ? nil : self.nav.topRoot(isPaired: self.appConfig.isPaired)
        return ZStack {
            if self.nav.journalRests {
                self.restingJournal(isCovered: top != nil)
                    // Out of sight at once, so none of it shows around a page that is arriving.
                    .opacity(top == nil ? 1 : 0)
                    .allowsHitTesting(top == nil)
            }
            if let top {
                self.topPage(top)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(self.reduceMotion ? nil : .easeOut(duration: 0.2), value: top != nil)
    }

    private func restingJournal(isCovered: Bool) -> some View {
        NavigationStack {
            self.destinationView(.journal, isResting: true)
                .environment(\.paneBesideDeck, !self.nav.homeHidden)
                .environment(\.isUnderPage, isCovered)
                .hiddenFromAssistiveTech(behindCover: isCovered || self.glowCurtain.isFullyOpen)
                .toolbar {
                    if self.nav.homeHidden { self.showHomeItem }
                }
        }
        .environment(\.pushShellDestination, { self.nav.selectFromDeck($0) })
    }

    private func topPage(_ root: ShellDestination) -> some View {
        @Bindable var nav = self.nav
        return NavigationStack(path: $nav.paneStack) {
            self.destinationView(root)
                .accessibilityHidden(self.glowCurtain.isFullyOpen)
                .toolbar {
                    if self.nav.paneRoot != nil {
                        self.closeTopItem
                    } else if self.nav.homeHidden, self.nav.paneStack.isEmpty {
                        self.showHomeItem
                    }
                }
                .navigationDestination(for: ShellDestination.self) { destination in
                    self.destinationView(destination)
                        .accessibilityHidden(self.glowCurtain.isFullyOpen)
                }
        }
        .environment(\.pushShellDestination, { destination in
            self.nav.paneStack.append(destination)
        })
    }

    private var closeTopItem: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { self.nav.closeTop() } label: {
                Label(AppStrings.ios_contentview_close(), systemImage: "xmark")
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityFocused(self.$topCloseFocused)
            .accessibilityIdentifier("shell.top.close")
        }
    }

    private var showHomeItem: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            // The size of Home's own first button, so it lands exactly where that one was.
            Button { self.nav.showHome() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
            }
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel(AppStrings.ios_shell_showhome())
            .accessibilityFocused(self.$showHomeFocused)
            .accessibilityIdentifier("shell.showHome")
        }
    }

    private func destinationView(_ destination: ShellDestination, isResting: Bool = false) -> ShellDestinationView {
        ShellDestinationView(
            destination: destination,
            journalMark: self.journalMark,
            journalPath: self.journalInitialPath,
            journalSocialJoinRequest: self.journalSocialJoinRequest,
            journalOpenID: self.journalOpenID,
            journalReconnectLocation: self.journalReconnectLocation,
            journalPageKeeper: self.journalPageKeeper,
            journalRests: isResting,
            onJournalInviteSettled: self.inviteSettled
        )
    }

#if DEBUG
    private var showsColumnVisibilityProbe: Bool {
        ProcessInfo.processInfo.arguments.contains("--ui-test")
    }

    private var columnVisibilityProbeIdentifier: String {
        self.nav.homeHidden ? "shell.columnVisibility.detailOnly" : "shell.columnVisibility.all"
    }
#endif

    /// The collapsed shell. One stack whose path is the two channels laid end to
    /// end, so a deck tap pushes and a back navigation returns to the deck.
    private var phoneStack: some View {
        NavigationStack(path: self.phonePath) {
            self.deckColumn
                // ⚠ Hidden from assistive tech HERE, inside the stack, not outside it.
                // A `NavigationStack` hosts its content separately, so an
                // `.accessibilityHidden` applied to the stack from outside does not
                // reach the deck — which is why this once used
                // `.accessibilityChildren { EmptyView() }`, the modifier that also
                // stopped the shell rendering. Applied to the content it simply works.
                .accessibilityHidden(self.presentedPane == .shelf || self.glowCurtain.isFullyOpen || self.phoneJournal.hidesUnderlyingFromAccessibility)
                .background {
                    NavigationBarAccessibilityHider(hidden: self.phoneJournal.hidesUnderlyingFromAccessibility)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .navigationDestination(for: ShellDestination.self) { destination in
                    self.destinationView(destination)
                        .accessibilityHidden(self.glowCurtain.isFullyOpen || self.phoneJournal.hidesUnderlyingFromAccessibility)
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.pushShellDestination, { destination in
            self.nav.paneStack.append(destination)
        })
    }

    /// `paneRoot` followed by `paneStack`. A nil root with a push still shows that
    /// push: the collapsed shell would otherwise drop it and the gap would leave the screen.
    /// Writing a shorter path back pops, and popping all the way clears the deck's selection.
    private var phonePath: Binding<[ShellDestination]> {
        Binding(
            get: {
                if self.nav.isTopParked { return [] }
                return Self.collapsedPhoneDestinations(
                    paneRoot: self.nav.paneRoot,
                    paneStack: self.nav.paneStack,
                    resolvedRoot: self.nav.resolvedPaneRoot(isPaired: self.appConfig.isPaired)
                )
            },
            set: { path in
                // What waits for room to come back isn't in this stack, so nothing here pops it.
                if self.nav.isTopParked, path.isEmpty { return }
                let resolved = self.nav.resolvedPaneRoot(isPaired: self.appConfig.isPaired)
                switch Self.collapsedPhonePathUpdate(
                    paneRoot: self.nav.paneRoot,
                    paneStack: self.nav.paneStack,
                    resolvedRoot: resolved,
                    written: path
                ) {
                case .ignore:
                    break
                case .select(let destination):
                    self.nav.selectFromDeck(destination)
                case .setStack(let stack):
                    self.nav.paneStack = stack
                case .pinDefaultAndSetStack(let stack):
                    self.nav.adoptDefaultRoot(isPaired: self.appConfig.isPaired)
                    self.nav.paneStack = stack
                }
            }
        )
    }

    /// The collapsed stack's path. A nil root shows nothing until there is a push to keep.
    static func collapsedPhoneDestinations(
        paneRoot: ShellDestination?,
        paneStack: [ShellDestination],
        resolvedRoot: ShellDestination
    ) -> [ShellDestination] {
        if let paneRoot {
            return [paneRoot] + paneStack
        }
        guard !paneStack.isEmpty else { return [] }
        return [resolvedRoot] + paneStack
    }

    /// What a write to the collapsed path means. An echo of a synthesized path is ignored
    /// so the stack is not cleared when the shell collapses.
    static func collapsedPhonePathUpdate(
        paneRoot: ShellDestination?,
        paneStack: [ShellDestination],
        resolvedRoot: ShellDestination,
        written: [ShellDestination]
    ) -> CollapsedPhonePathUpdate {
        if paneRoot == nil {
            let synthesized = Self.collapsedPhoneDestinations(
                paneRoot: nil,
                paneStack: paneStack,
                resolvedRoot: resolvedRoot
            )
            if written == synthesized {
                return .ignore
            }
            if written.first == resolvedRoot {
                return .pinDefaultAndSetStack(Array(written.dropFirst()))
            }
        }
        guard let root = written.first else {
            return .select(nil)
        }
        if root == paneRoot {
            return .setStack(Array(written.dropFirst()))
        }
        return .select(root)
    }

    private var deckColumn: some View {
        DayHomeView(
            journalState: self.dayHomeJournalState,
            journalMark: self.journalMark,
            homeChrome: self.homeChrome,
            onOpenJournal: { self.openJournalFromHome() },
            onOpenJournalSetup: { self.openJournalSetup() },
            onOpenSources: { self.openSources() },
            onOpenYourSolstone: { self.openYourSolstone() },
            onOpenStatus: { self.openStatus() },
            sourcesBadgeVisible: self.sourcesBadgeVisible,
            shelfOpen: self.presentedPane == .shelf,
            inSplitSidebar: !self.isPhoneShell,
            sideWidth: max(
                0, (self.sides?.home ?? (self.window.size.width - self.window.trailingInset)) - self.window.leadingInset
            ),
            windowCorner: self.window.leadingCorner,
            isTuckedAway: self.nav.homeHidden && !self.isPhoneShell,
            journalHidesHomePill: self.isPhoneShell && self.phoneJournal.hidesHomePill,
            journalCoversHome: self.isPhoneShell && self.phoneJournal.hidesUnderlyingFromAccessibility,
            homeScrollBox: self.isPhoneShell ? self.homeScrollBox : nil,
            onJournalPillFrameChange: self.isPhoneShell ? { frame in
                self.homeJournalPillFrame = frame
                self.phoneJournal.updateHomePillBottomY(frame.maxY)
            } : nil
        )
        .overlay(alignment: .leading) {
            if self.isPhoneShellAtRest {
                ShelfHitStrip(onOpen: { self.openYourSolstone() })
            }
        }
    }

    /// The edge gestures and the hit strip belong to the phone shell only: on
    /// iPad the leading edge is the system sidebar swipe and the top edge is the
    /// menu bar.
    private var isPhoneShellAtRest: Bool {
        self.isPhoneShell && (self.nav.isTopParked || !self.nav.hasTop)
    }

    /// The four fixed openers, plus the journal-setup door.
    ///
    /// The shape decision sits here, above the split: at regular width each one
    /// replaces the pane root; collapsed, each one keeps the phone shell's own
    /// presentation. `applyDebugSeeds()` routes through these same methods so the
    /// seed and the real opener cannot drift.
    // MARK: Web Tiles

    private func installWebTileHooks() {
        let opener = WebTileOpener.shared
        opener.add(.init(
            navigation: self.nav,
            journal: self.journalPageKeeper,
            openJournal: { path in self.openJournal(path: path) },
            showRecord: { record in
                if opener.coverAnchor != nil {
                    opener.record = record
                } else {
                    // The record goes over the tile, in a page of its own, and back returns to the
                    // tile. The scene's one kept page stays as it is underneath.
                    self.nav.paneStack.append(.journalRecord(record.journalPath))
                }
            }
        ))
    }

    private func showWebTile() {
        let opener = WebTileOpener.shared
        guard self.hasWebTile, let tileId = opener.tileId else { return }
        let presentation = opener.shown
        if self.nav.presentTileInPane(tileId, collapsed: self.isPhoneShell, overJournal: !self.nav.journalRests && self.isJournalMounted, removed: { [weak opener] in
            guard let opener, opener.shown == presentation, opener.coverAnchor == nil else { return }
            opener.ownerClosed()
        }) {
            opener.coverAnchor = nil
            return
        }
        if opener.coverAnchor == nil { opener.coverAnchor = opener.topCoverAnchor(in: self.nav) }
        if opener.coverAnchor == nil {
            // A cold link can arrive before the shell has an anchor.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard opener.shown == presentation, self.hasWebTile, opener.coverAnchor == nil,
                      !self.nav.hasPresentedTile else { return }
                if let anchor = opener.topCoverAnchor(in: self.nav) { opener.coverAnchor = anchor } else { opener.ownerClosed() }
            }
        }
    }

    /// The owner's tap on home's journal button. Only a tap wakes a sleeping retry: deferred opens,
    /// sheet handoffs, links and launch arguments go straight to `openJournal(path:)`.
    private func openJournalFromHome() {
        Task { await self.tunnelManager.wakeForOpen() }
        self.openJournal()
    }

    private func openJournal(path: String = "/") {
        // At rest it is open already, wherever the owner left it, an invite included.
        if self.nav.journalRests, path == "/", self.noticeLimitation == nil {
            self.pendingJournalHandoff = nil
            self.deferredJournalOpenTask?.cancel()
            self.deferredJournalOpenTask = nil
            return self.nav.goToJournal()
        }
        // Finish any in-flight animated phone close BEFORE writing the new open's path/keeper state
        // so `onDidCompleteClose` -> `journalWasClosed()` cannot clobber the new open.
        self.phoneJournal.finalizeClosingIfNeeded()
        self.journalPageKeeper.journalOpened()
        self.deferredJournalOpenTask?.cancel()
        self.deferredJournalOpenTask = nil
        self.journalInitialPath = path
        self.journalSocialJoinRequest = nil
        self.journalOpenID = UUID()
        self.nav.noteJournalNavigation()
        if self.isPhoneShell, self.pendingJournalHandoff != nil {
            self.pendingJournalHandoff = .path(path)
            return
        }
        let active = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: self.presentedPane == .status,
            showingSources: self.showingSources,
            showingJournalLives: self.showingJournalLives,
            showingNoticeRecovery: self.noticeLimitation != nil,
            presentedPaneIsJournal: self.phoneJournal.isOpen
        )
        switch PhoneJournalSheetHandoff.decision(isPhoneShell: self.isPhoneShell, activeSheet: active) {
        case .presentJournalNow:
            self.pendingJournalHandoff = nil
            if self.isPhoneShell {
                if self.presentedPane == .shelf {
                    self.presentedPane = nil
                }
                self.phoneJournal.open(
                    returnTarget: self.phoneJournalReturnTarget,
                    prefersCrossFade: self.prefersJournalCrossFade,
                    animated: true
                )
            } else {
                self.nav.selectFromDeck(.journal)
            }
        case .dismissSheetFirst(let sheet):
            self.pendingJournalHandoff = .path(path)
            self.dismissSheetForJournalHandoff(sheet)
        }
    }

    private func inviteSettled(_ request: PendingSocialJoinState.OpenRequest, at path: String) {
        self.settledInvite = (request.id, path)
        if self.nav.journalRests { self.endSettledInvite() }
    }

    /// An invite is done with once the journal is open at the page it led to. Every new pane would
    /// ask for it again. With one side the journal is still closed as a whole, and it stays with it.
    private func endSettledInvite() {
        guard let settled = self.settledInvite, settled.request == self.journalSocialJoinRequest?.id else { return }
        self.journalInitialPath = settled.path
        self.journalSocialJoinRequest = nil
    }

    private func openSocialJoin(_ request: PendingSocialJoinState.OpenRequest) {
        self.phoneJournal.finalizeClosingIfNeeded()
        self.journalPageKeeper.journalOpened()
        self.deferredJournalOpenTask?.cancel()
        self.deferredJournalOpenTask = nil
        self.journalInitialPath = "/"
        self.journalSocialJoinRequest = request
        self.journalOpenID = request.id
        self.nav.noteJournalNavigation()
        if self.isPhoneShell, self.pendingJournalHandoff != nil {
            self.pendingJournalHandoff = .socialJoin(request)
            return
        }
        let active = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: self.presentedPane == .status,
            showingSources: self.showingSources,
            showingJournalLives: self.showingJournalLives,
            showingNoticeRecovery: self.noticeLimitation != nil,
            presentedPaneIsJournal: self.phoneJournal.isOpen
        )
        switch PhoneJournalSheetHandoff.decision(isPhoneShell: self.isPhoneShell, activeSheet: active) {
        case .presentJournalNow:
            self.pendingJournalHandoff = nil
            if self.isPhoneShell {
                if self.presentedPane == .shelf {
                    self.presentedPane = nil
                }
                self.phoneJournal.open(
                    returnTarget: self.phoneJournalReturnTarget,
                    prefersCrossFade: self.prefersJournalCrossFade,
                    animated: true
                )
            } else {
                self.nav.selectFromDeck(.journal)
            }
        case .dismissSheetFirst(let sheet):
            self.pendingJournalHandoff = .socialJoin(request)
            self.dismissSheetForJournalHandoff(sheet)
        }
    }

    private func dismissSheetForJournalHandoff(_ sheet: PhoneJournalSheetHandoff.ActiveSheet) {
        switch sheet {
        case .journal:
            if self.pendingJournalHandoff == .noticeRecovery || self.pendingJournalHandoff == .sources {
                self.presentedPane = nil
            }
            self.closePhoneJournal(fromUserAction: false, animated: false)
        case .noticeRecovery:
            self.noticeLimitation = nil
        case .status:
            self.presentedPane = nil
        case .sources:
            self.showingSources = false
        case .journalLives:
            self.showingJournalLives = false
        case .none:
            break
        }
    }

    private func resumePendingJournalHandoffIfNeeded() {
        guard let pending = self.pendingJournalHandoff else { return }
        self.pendingJournalHandoff = nil
        switch pending {
        case .path(let path):
            self.openJournal(path: path)
        case .socialJoin(let request):
            self.openSocialJoin(request)
        case .journalSetup:
            self.openJournalSetup()
        case .status:
            self.openStatus()
        case .sources:
            self.presentedPane = nil
            self.showingSources = true
        case .noticeRecovery:
            self.syncNoticeLimitation()
        case .retryNotice:
            self.presentedLimitationKey = nil
            if self.tunnelManager.activeConnection == nil {
                Task { await self.tunnelManager.retryNow() }
            }
            self.pendingRoute.retryOpen()
        }
    }

    private func reconcileImportsAfterJournalClose() {
        self.appConfig.sourcesCatalog.refresh(force: true)
        guard let holder = self.shareTransferHolder else { return }
        let appConfig = self.appConfig
        let tunnelManager = self.tunnelManager
        let port = tunnelManager.activeConnection?.port
        let instanceID = appConfig.deviceID
        let isPaired = appConfig.isPaired
        let markConfirmed = appConfig.journalSendConfirmed
        Task {
            await holder.reconcileReadyToReview(
                localPort: port,
                instanceID: instanceID,
                isPaired: isPaired,
                markConfirmed: markConfirmed,
                isPairingCurrent: {
                    appConfig.isPaired
                        && appConfig.journalSendConfirmed
                        && !holder.isPairingRefused
                        && appConfig.deviceID == instanceID
                        && tunnelManager.activeConnection?.port == port
                }
            )
        }
    }

    private func applyPendingJournalOpenIfNeeded() {
        guard WebTileOpener.shared.isLastUsed(self.nav) else { return }
        if let socialRequest = self.pendingSocialJoin.consume(
            pairingPresented: self.journalOpenBlockedByPairing,
            isPaired: self.appConfig.isPaired,
            journalSendConfirmed: self.appConfig.journalSendConfirmed
        ) {
            self.openSocialJoin(socialRequest)
            return
        }
        guard let request = self.pendingJournalOpen.consume(pairingPresented: self.journalOpenBlockedByPairing) else { return }
        self.deferredJournalOpenTask?.cancel()
        self.deferredJournalOpenTask = nil

        let opener = WebTileOpener.shared
        let action = JournalForegroundRouting.decide(
            path: request.path,
            preserveIfVisible: request.preserveIfVisible,
            isPhoneShell: self.isPhoneShell,
            presentedPaneIsJournal: self.phoneJournal.isOpen,
            presentedPaneIsNil: self.presentedPane == nil && !self.phoneJournal.isOpen,
            showingSources: self.showingSources,
            showingJournalLives: self.showingJournalLives,
            paneRoot: self.nav.paneRoot,
            paneStack: self.nav.paneStack,
            resolvedPaneRoot: self.nav.topRoot(isPaired: self.appConfig.isPaired) ?? .journal,
            hasSocialJoinRequest: self.journalSocialJoinRequest != nil,
            phoneWebTileShowing: self.isPhoneShell && self.hasWebTile,
            phoneWebTileCoverAnchored: self.isPhoneShell && self.hasWebTile && opener.coverAnchor != nil
        )
        switch action {
        case .preserveCurrent(let dismissCover):
            if dismissCover {
                opener.ownerClosed()
            }
        case .popToMountedJournalRoot:
            self.nav.goToJournal()
        case .openNow(let path, let dismissCover):
            if dismissCover {
                opener.ownerClosed()
            }
            self.openJournal(path: path)
        case .dismissPhoneCoverThenDeferOpen(let path):
            opener.ownerClosed()
            let preserve = request.preserveIfVisible
            self.deferredJournalOpenTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                let outcome = JournalForegroundRouting.resolveDeferredOpen(
                    path: path,
                    isCancelled: Task.isCancelled,
                    hasPendingJournalRequest: self.pendingJournalOpen.request != nil,
                    hasPendingSocialJoin: self.pendingSocialJoin.pendingOpen != nil,
                    pairingBlocked: self.journalOpenBlockedByPairing
                )
                self.deferredJournalOpenTask = nil
                switch outcome {
                case .cancelled, .superseded:
                    break
                case .requeueForPairing:
                    self.pendingJournalOpen.open(path: path, preserveIfVisible: preserve)
                case .openNow(let deferredPath):
                    self.openJournal(path: deferredPath)
                }
            }
        }
    }

    private var journalOpenBlockedByPairing: Bool {
        self.pairFlowRouter.request != nil || self.pairFlowPresence.isPresent
    }

    private var hasBlockingPresentationForGlow: Bool {
        if self.noticeLimitation != nil {
            return true
        }
        guard self.isPhoneShell else { return false }
        return self.phoneJournal.isActive
            || self.presentedPane == .status
            || self.showingSources
            || self.showingJournalLives
            || (self.hasWebTile && WebTileOpener.shared.coverAnchor != nil)
    }

    private func dismissBlockingPresentationsForGlow() {
        self.pendingJournalHandoff = nil
        self.deferredJournalOpenTask?.cancel()
        self.deferredJournalOpenTask = nil
        self.pendingJournalOpen.request = nil
        self.closePhoneJournal(fromUserAction: false, animated: false)
        self.presentedPane = nil
        self.showingSources = false
        self.showingJournalLives = false
        if self.noticeLimitation != nil {
            self.programmaticNoticeDismiss = true
            self.noticeLimitation = nil
        }
        if self.isPhoneShell && self.hasWebTile {
            WebTileOpener.shared.ownerClosed()
        }
    }

    private func openJournalSetup() {
        if self.isPhoneShell {
            self.closePhoneJournal(fromUserAction: false, animated: false)
            if self.showingSources {
                self.pendingJournalHandoff = .journalSetup
                self.showingSources = false
            } else if self.presentedPane == .status {
                self.pendingJournalHandoff = .journalSetup
                self.presentedPane = nil
            } else {
                self.showingJournalLives = true
            }
        } else {
            self.nav.selectFromDeck(.journalSetup)
        }
    }

    private func openSources() {
        if self.isPhoneShell {
            self.closePhoneJournal(fromUserAction: false, animated: false)
            self.showingSources = true
        } else {
            self.nav.selectFromDeck(.addMore)
        }
    }

    private func openYourSolstone() {
        if self.isPhoneShell {
            self.closePhoneJournal(fromUserAction: false, animated: false)
            self.presentedPane = .shelf
        } else {
            self.nav.selectFromDeck(.shelf)
        }
    }

    private func openStatus() {
        if Self.journalGapVisitMayStart(
            sceneIsActive: self.scenePhase == .active,
            surfaceVisible: self.journalGapSurfaceVisible
        ) {
            Task { await self.beginJournalGapVisit() }
        }
        if self.isPhoneShell {
            self.closePhoneJournal(fromUserAction: false, animated: false)
            self.presentedPane = .status
        } else {
            self.nav.selectFromDeck(.status)
        }
    }

    /// A visit starts only while the scene is active and the status content is showing.
    static func journalGapVisitMayStart(sceneIsActive: Bool, surfaceVisible: Bool) -> Bool {
        sceneIsActive && surfaceVisible
    }

    /// Whether the status content is on screen, which is what a visit is. With one side it is the
    /// sheet, with two it is on the right. A push that covers it ends the visit, and a turn, a fold
    /// or a resize that keeps it on screen doesn't. On-this-device is a path value.
    private var journalGapSurfaceVisible: Bool {
        self.statusSurfaceVisible || self.onThisDeviceVisible
    }

    private var statusSurfaceVisible: Bool {
        if self.isPhoneShell {
            return self.presentedPane == .status && self.statusPath.isEmpty
        }
        if self.nav.paneStack.contains(.status) { return true }
        return self.nav.paneStack.isEmpty
            && self.nav.topRoot(isPaired: self.appConfig.isPaired) == .status
    }

    private var onThisDeviceVisible: Bool {
        if self.isPhoneShell && self.presentedPane == .status {
            return self.statusPath.last == .onThisDevice
        }
        return !self.nav.isTopParked && self.nav.paneStack.contains(.onThisDevice)
    }

    /// Starts a visit when none is underway. A visit already showing does not mark a later loss.
    private func captureJournalGapIfVisible() async {
        await self.requestJournalGapVisit(fresh: false)
    }

    /// The scene became active, or the owner opened status that was already showing.
    private func beginJournalGapVisit() async {
        await self.requestJournalGapVisit(fresh: true)
    }

    private func requestJournalGapVisit(fresh: Bool) async {
        await self.journalGapVisit.requestStart(
            fresh: fresh,
            isShowing: {
                Self.journalGapVisitMayStart(
                    sceneIsActive: self.scenePhase == .active,
                    surfaceVisible: self.journalGapSurfaceVisible
                )
            },
            refresh: { await self.mobileSegmentTransferHolder.refreshJournalGapNotice() },
            live: { self.mobileSegmentTransferHolder.journalGapNotice.losses },
            store: self.mobileSegmentTransferHolder.journalEvents
        )
        self.mobileSegmentTransferHolder.refreshJournalGap()
    }

    private func recomputeJournalGapAtDayBoundary() async {
        while !Task.isCancelled {
            guard self.scenePhase == .active else { return }
            let delay = JournalGapNotice.delayUntilNextDay(from: Date())
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled, self.scenePhase == .active else { return }
            await self.mobileSegmentTransferHolder.refreshJournalGapNotice()
        }
    }

    private var isStatusPresented: Binding<Bool> {
        Binding(
            get: { self.presentedPane == .status },
            set: { if !$0, self.presentedPane == .status { self.presentedPane = nil } }
        )
    }

    @ViewBuilder
    private var statusSheet: some View {
        NavigationStack(path: self.$statusPath) {
            Group {
                if self.reduceMotion || self.prefersCrossFade {
                    StatusPane(presentation: .phoneModal, journalMark: self.journalMark)
                } else {
                    StatusPane(presentation: .phoneModal, journalMark: self.journalMark)
                        .navigationTransition(.zoom(sourceID: HomeChromeID.status, in: self.homeChrome))
                }
            }
            .navigationDestination(for: ShellDestination.self) { destination in
                ShellDestinationView(
                    destination: destination,
                    journalMark: self.journalMark,
                    journalPath: self.journalInitialPath,
                    journalSocialJoinRequest: self.journalSocialJoinRequest,
                    journalOpenID: self.journalOpenID,
                    journalReconnectLocation: self.journalReconnectLocation
                )
            }
        }
        .environment(\.pushShellDestination, { destination in
            self.statusPath.append(destination)
        })
        .presentationDetents([.medium, .large], selection: self.$statusDetent)
        .presentationDragIndicator(.visible)
        .presentationBackground(Color.deckGround)
        .containerShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// The stored mark, suppressed under UI test so seeded fixtures stay authoritative.
    ///
    /// ⚠ Without the guard a mark persisted by an earlier run would leak into
    /// `--ui-test-no-journal`, which asserts the *generic* mark renders.
    static func storedJournalMark() -> JournalMark? {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-test") { return nil }
#endif
        return JournalMarkStore().load()
    }

    /// Renders the stored mark immediately, then makes sure it's the one derived from the CA this
    /// pairing pinned. A pairing stored before this device derived marks gets its mark here, once:
    /// it isn't refused or asked about again, and no tunnel is needed.
    ///
    /// ⛔ **A failed or absent connection never blanks the mark.** The mark belongs to the
    /// *pairing*, not the connection. If it can't be computed, `JournalIdentity.select` draws a
    /// confirmed pairing's nil mark as unavailable.
    private func refreshJournalMark() async {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-test") { return }
#endif
        guard let pairing = self.appConfig.loadStoredPairing() else { return }
        let mark = await JournalMarkDerivation.mark(forCAChainPEM: pairing.caChainPEM, store: self.journalMarkStore)
        guard !Task.isCancelled else { return }
        self.journalMark = mark
    }

    /// Pairing a different journal in place of this one ends the old pairing without an unpair,
    /// so the old journal's mark goes with it here; forgetting has already cleared the store.
    /// A first pairing (from no journal) changes nothing here: there was no old mark to drop.
    private func journalChanged(from priorInstanceID: String, to currentInstanceID: String) {
#if DEBUG
        // UI-test seeding rewrites the device id on every launch; it is not a new journal.
        if ProcessInfo.processInfo.arguments.contains("--ui-test") { return }
#endif
        guard !priorInstanceID.isEmpty, priorInstanceID != currentInstanceID else { return }
        self.journalReconnectLocation.reset()
        // The journal may be open at rest, and then no closing has reset what it was opened at.
        self.journalInitialPath = "/"
        self.journalSocialJoinRequest = nil
        self.nav.journalReplaced()
        if !currentInstanceID.isEmpty {
            self.journalMarkStore.clear()
        }
        self.journalMark = Self.storedJournalMark()
    }

    private func applyDebugSeeds() {
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-test") else { return }
        self.sunArcDebugOverride = SunArcBackgroundDebugScene.sceneOverride(for: arguments)
        if arguments.contains("--ui-test-journal-mark"),
           !arguments.contains("--ui-test-no-journal")
        {
            self.journalMark = .uiTestSample
        }
        if arguments.contains("--ui-test-seed-unknown-journal") {
            self.tunnelManager.seedUnknownJournalsForUITest()
        }
        if let rawCatalog = arguments.first(where: { $0.hasPrefix("--ui-test-sources-catalog=") }) {
            let mode = String(rawCatalog.dropFirst("--ui-test-sources-catalog=".count))
            switch mode {
            case "populated":
                self.appConfig.sourcesCatalog.seedForUITest(.loaded(SourcesCatalogDebugFixtures.populated()))
            case "single-review":
                self.appConfig.sourcesCatalog.seedForUITest(.loaded(SourcesCatalogDebugFixtures.singleReview()))
            case "two-reviews":
                self.appConfig.sourcesCatalog.seedForUITest(.loaded(SourcesCatalogDebugFixtures.twoReviews()))
            case "devices-unavailable":
                self.appConfig.sourcesCatalog.seedForUITest(.loaded(SourcesCatalogDebugFixtures.populated(devicesUnavailable: true)))
            case "unsupported":
                self.appConfig.sourcesCatalog.seedForUITest(.unsupported)
            case "unavailable":
                self.appConfig.sourcesCatalog.seedForUITest(.unavailable)
            default:
                break
            }
        }
        if let rawTiles = arguments.first(where: { $0.hasPrefix("--ui-test-tiles=") }) {
            switch String(rawTiles.dropFirst("--ui-test-tiles=".count)) {
            case "on":
                self.appConfig.tilePins.seedForUITest(availability: .on("ui-test"), pins: TilePinsDebugFixtures.pins, icons: TilePinsDebugFixtures.icons)
            case "offline":
                self.appConfig.tilePins.seedForUITest(availability: .unknown, pins: TilePinsDebugFixtures.pins, icons: TilePinsDebugFixtures.icons)
            case "dark":
                // A stored list with tiles off: nothing may be drawn.
                self.appConfig.tilePins.seedForUITest(availability: .off, pins: TilePinsDebugFixtures.pins, icons: TilePinsDebugFixtures.icons)
            default:
                break
            }
        }
        if let raw = arguments.first(where: { $0.hasPrefix("--ui-test-open-pane=") }) {
            let pane = String(raw.dropFirst("--ui-test-open-pane=".count))
            switch pane {
            case "status":
                self.openStatus()
            case "journal":
                self.openJournal()
            case "journalSetup":
                self.openJournalSetup()
            case "shelf":
                self.openYourSolstone()
            case "addMore":
                self.openSources()
            case "import":
                self.nav.selectFromDeck(.import)
            case "shelfJournal":
                self.nav.selectFromDeck(.shelfJournal)
            case "shelfThisDevice":
                self.nav.selectFromDeck(.shelfThisDevice)
            case "shelfNotifications":
                self.nav.selectFromDeck(.shelfNotifications)
            case "shelfHelp":
                self.nav.selectFromDeck(.shelfHelp)
            case "shelfAbout":
                self.nav.selectFromDeck(.shelfAbout)
            case "source:audio":
                self.nav.selectFromDeck(.source(.audio))
            case "source:location":
                self.nav.selectFromDeck(.source(.location))
            case "source:screencast":
                self.nav.selectFromDeck(.source(.screencast))
            case "source:watch":
                self.nav.selectFromDeck(.source(.watch))
            case "source:calendar":
                self.nav.selectFromDeck(.source(.calendar))
            case "source:obsidian":
                self.nav.selectFromDeck(.source(.obsidian))
            case "source:safari":
                self.nav.selectFromDeck(.source(.safari))
            case "source:screenshots":
                self.nav.selectFromDeck(.source(.screenshots))
#if SOLSTONE_PHOTOS_LIBRARY
            case "source:photos":
                self.nav.selectFromDeck(.source(.photos))
#endif
            default:
                break
            }
        }
#endif
    }

    private var unpairedHasWaitingMemories: Bool {
        guard !self.appConfig.isPaired else { return false }
        #if SOLSTONE_PHOTOS_LIBRARY
        let photoCount = self.photosSourceHandle?.source.outboxWaitingCount ?? 0
        #else
        let photoCount = 0
        #endif
        let total = self.mobileSegmentTransferHolder.pendingCount
            + (self.watchUploaderHolder?.pendingCount ?? 0)
            + (self.shareTransferHolder?.pendingCount ?? 0)
            + (self.calendarTransferHolder?.pendingCount ?? 0)
            + (self.safariSource?.waitingCount ?? 0)
            + (self.obsidianTransferHolder?.pendingCount ?? 0)
            + (self.screenshotsSourceHandle?.source.waitingCount ?? 0)
            + photoCount
            + (self.foldersSourceHandle?.source.waitingCount ?? 0)
            + (self.appConfig.glowSession?.pendingCount ?? 0)
        return total > 0
    }

    private var sourcesBadgeVisible: Bool {
        [
            sourceState(
                for: self.observerManager.state,
                paused: self.observerSourcePauseState.isPaused,
                enrolled: self.observerManager.isEnrolled,
                microphoneTaken: self.observerManager.microphoneTakenPause
            ),
            self.locationManager.sourceState,
            screencastSourceState(for: self.screencastManager.state, enrolled: self.screencastManager.isEnrolled),
        ].contains(where: \.showsSourcesBadge)
    }

    // Inline switch is pinned by ConnectionSyncGrepTests:9-14 and
    // IntegrationGateG4G5ConnectionSyncTests:176-186. Do not replace with
    // dayHomeJournalState(isPaired:status:).
    private var dayHomeJournalState: DayHomeJournalState {
        if !self.appConfig.isPaired {
            return .noJournal
        }
        switch self.connectionSyncModel.status {
        case .connectedIdle, .connectedWaiting, .connectedTransferring:
            return .linkedOnline
        case .offline, .connecting, .reconnecting, .unreachable:
            return .linkedOffline
        }
    }

    private var noticeTunnelStage: String {
        if let port = self.tunnelManager.activeConnection?.port {
            return "port:\(port)"
        }
        switch self.tunnelManager.state {
        case .connecting:
            return "connecting"
        case .disconnected:
            return "disconnected"
        case .connected:
            return "closed"
        case .error:
            return "error"
        }
    }

    private var noticeProbeToken: String {
        guard !self.noticeSceneID.isEmpty,
              self.noticeSceneID == self.pendingRoute.claimingSceneID(),
              let notice = self.pendingRoute.notice,
              notice.open != nil
        else { return "" }
        let retryable = notice.destination == nil
            || notice.shownLimitation == .offline
            || notice.shownLimitation == .locked
            || notice.shownLimitation == .denied
        guard retryable else { return "" }
        return "\(self.noticeSceneID)|\(notice.intent)|\(self.noticeTunnelStage)|\(self.scenePhase)|\(self.pendingRoute.probeEpoch)"
    }

    private func refreshNoticePairing() {
        let protected = UIApplication.shared.isProtectedDataAvailable
        // Same gate as AppDelegate. A thrown read is not an unpair, so a held tap survives it.
        if protected, !self.appConfig.isPaired {
            _ = self.appConfig.retrySettleIfNeeded()
        }
        let snapshot = self.appConfig.store.snapshot()
        let reload = self.pairingReload(protected: protected, snapshotPaired: snapshot.pairing != nil)
        let gate = NoticeRecovery.classifyRefresh(
            protectedAvailable: protected,
            snapshotPaired: snapshot.pairing != nil,
            generation: snapshot.pairingGeneration,
            fingerprint: snapshot.pairing?.fingerprint,
            reload: reload
        )
        self.pendingRoute.resolveUnlock(gate: gate)
    }

    /// Nil from a readable keychain is a confirmed unpair. A throw is not.
    private func pairingReload(protected: Bool, snapshotPaired: Bool) -> PairingReload {
        do {
            return try NoticeRecovery.reloadPairing(protected: protected, snapshotPaired: snapshotPaired) {
                guard let pairing = try self.appConfig.store.reloadPairingFromKeychain() else { return nil }
                let loaded = self.appConfig.store.snapshot()
                return (generation: loaded.pairingGeneration, fingerprint: pairing.fingerprint)
            }
        } catch {
            mainTabLog.error("pairing read unavailable: \(String(describing: error), privacy: .public)")
            return .unavailable
        }
    }

    private func dropNoticeIfPairingChanged() {
        let protected = UIApplication.shared.isProtectedDataAvailable
        let snapshot = self.appConfig.store.snapshot()
        if snapshot.pairing != nil {
            self.pendingRoute.notePairing(generation: snapshot.pairingGeneration, paired: true)
            return
        }
        switch self.pairingReload(protected: protected, snapshotPaired: false) {
        case .absent:
            self.pendingRoute.notePairing(generation: snapshot.pairingGeneration, paired: false)
        case .present(let generation, _):
            self.pendingRoute.notePairing(generation: generation, paired: true)
        case .unavailable, .notNeeded:
            return
        }
    }

    private func resolveNoticeIfNeeded() async {
        guard !self.noticeProbeToken.isEmpty,
              !self.noticeSceneID.isEmpty,
              self.noticeSceneID == self.pendingRoute.claimingSceneID()
        else { return }
        guard let notice = self.pendingRoute.notice, notice.open != nil else { return }
        let intent = notice.intent
        guard self.appConfig.isPaired else {
            self.dropNoticeIfPairingChanged()
            return
        }
        guard let port = self.tunnelManager.activeConnection?.port else {
            let connecting: Bool
            let disconnected: Bool
            switch self.tunnelManager.state {
            case .connecting:
                connecting = true
                disconnected = false
            case .disconnected:
                connecting = false
                disconnected = true
            case .connected, .error:
                connecting = false
                disconnected = false
            }
            if let graceMs = NoticeRecovery.connectingGraceMilliseconds(
                tunnelConnecting: connecting,
                tunnelDisconnected: disconnected,
                hasShownLimitation: notice.shownLimitation != nil
            ) {
                try? await Task.sleep(for: .milliseconds(graceMs))
                guard !Task.isCancelled else { return }
                guard let current = self.pendingRoute.notice, current.intent == intent else { return }
                if let connectedPort = self.tunnelManager.activeConnection?.port {
                    let pair = await NoticeProbe.classify(port: connectedPort)
                    guard !Task.isCancelled else { return }
                    self.pendingRoute.noteProbe(intent: intent, list: pair.list, ready: pair.ready)
                    return
                }
            }
            self.pendingRoute.noteProbe(intent: intent, list: .offline, ready: .offline)
            return
        }
        let pair = await NoticeProbe.classify(port: port)
        guard !Task.isCancelled else { return }
        self.pendingRoute.noteProbe(intent: intent, list: pair.list, ready: pair.ready)
    }

    /// A tapped notice opens once the journal is unlocked. With the journal at rest something may
    /// be on top of the lock, and then the owner has to be taken to it first.
    private var serialWaitingForUnlock: Int? {
        guard self.nav.journalRests, self.scenePhase == .active, self.isKeyScene,
              self.journalPageKeeper.admission.covered, self.pendingRoute.notice?.open != nil
        else { return nil }
        return self.pendingRoute.presentSerial
    }

    private func openPendingNotice() {
        guard let notice = self.pendingRoute.notice,
              let path = notice.destinationPath,
              self.noticeSceneID == self.pendingRoute.claimingSceneID()
        else { return }
        let key = "\(notice.intent)|\(path)"
        let attempts = self.noticeOpenAttempts[key] ?? 0
        let journalShowing = self.isJournalShowing
        guard NoticeRecovery.shouldPresentNotice(
            key: key,
            appliedKey: self.appliedNoticeKey,
            appliedSerial: self.appliedPresentSerial,
            serial: self.pendingRoute.presentSerial,
            journalShowing: journalShowing,
            limitation: notice.shownLimitation,
            pageFailed: notice.pageFailed,
            failedAttempts: attempts
        ) else { return }
        if notice.pageFailed {
            self.noticeOpenAttempts[key] = attempts + 1
        }
        self.appliedNoticeKey = key
        self.appliedPresentSerial = self.pendingRoute.presentSerial
        self.openJournal(path: path)
    }

    private func syncNoticeLimitation() {
        let claimsScene = !self.noticeSceneID.isEmpty
            && self.noticeSceneID == self.pendingRoute.claimingSceneID()
        let limitation = claimsScene
            ? (self.pendingRoute.notice?.shownLimitation ?? self.pendingRoute.surfaceLimitation)
            : nil
        guard let limitation, limitation != .pageFailed else {
            if self.noticeLimitation != nil {
                self.programmaticNoticeDismiss = true
            }
            self.noticeLimitation = nil
            self.presentedLimitationKey = nil
            if self.pendingJournalHandoff == .noticeRecovery {
                self.pendingJournalHandoff = nil
            }
            return
        }
        guard self.pendingJournalHandoff == nil else { return }
        let key = NoticeRecovery.limitationKey(
            intent: self.pendingRoute.notice?.intent,
            presentSerial: self.pendingRoute.presentSerial,
            limitation: limitation
        )
        guard self.presentedLimitationKey != key else { return }
        let active = PhoneJournalSheetHandoff.activeSheet(
            presentedPaneIsStatus: self.presentedPane == .status,
            showingSources: self.showingSources,
            showingJournalLives: self.showingJournalLives,
            showingNoticeRecovery: self.noticeLimitation != nil,
            presentedPaneIsJournal: self.phoneJournal.isOpen
        )
        switch PhoneJournalSheetHandoff.recoveryDecision(isPhoneShell: self.isPhoneShell, activeSheet: active) {
        case .presentJournalNow:
            self.programmaticNoticeDismiss = false
            self.preservingNoticeOnRecoveryDismiss = false
            self.presentedLimitationKey = key
            self.noticeLimitation = limitation
        case .dismissSheetFirst(let sheet):
            self.pendingJournalHandoff = .noticeRecovery
            self.dismissSheetForJournalHandoff(sheet)
        }
    }

    /// Try the open again. Dismissing the sheet does not drop the pending notice.
    private func retryPresentedNotice() {
        guard self.noticeLimitation != nil else { return }
        // Defer reconnect and probe until the recovery sheet finishes dismissing so
        // neither a fast loopback reply nor a reconnect races the dismiss animation.
        self.pendingJournalHandoff = .retryNotice
        self.noticeLimitation = nil
    }

    /// Opening history is the explicit abandonment of a pending item. A probe that
    /// cannot offer the page leaves the recovery sheet and the pending notice in place.
    private func openHistoryFromRecovery() async {
        guard self.noticeLimitation != nil,
              self.appConfig.isPaired,
              let port = self.tunnelManager.activeConnection?.port
        else { return }
        let report = await NoticeProbe.classify(port: port)
        guard !Task.isCancelled, self.noticeLimitation != nil else { return }
        let destination = NoticeRecovery.decideSettings(list: report.list, ready: report.ready)
        guard case .url = destination else {
            if case .withheld(let limitation) = destination {
                self.presentedLimitationKey = nil
                self.noticeLimitation = limitation
            }
            return
        }
        let generation = self.appConfig.store.snapshot().pairingGeneration
        self.preservingNoticeOnRecoveryDismiss = true
        self.presentedLimitationKey = nil
        self.pendingRoute.storeSettingsOpen(pairingGeneration: generation)
    }

    private func apply(_ route: NotificationRoute) {
        switch route {
        case .today:
            self.pendingJournalHandoff = nil
            self.showingSources = false
            self.showingJournalLives = false
            self.closePhoneJournal(fromUserAction: false, animated: false)
            self.presentedPane = nil
            self.noticeLimitation = nil
            self.pendingRoute.route = nil
        case .sources:
            self.pendingRoute.route = nil
            if !self.isPhoneShell {
                self.pendingJournalHandoff = nil
                self.noticeLimitation = nil
                return self.nav.selectFromDeck(.addMore)
            }
            let active = PhoneJournalSheetHandoff.activeSheet(
                presentedPaneIsStatus: self.presentedPane == .status,
                showingSources: self.showingSources,
                showingJournalLives: self.showingJournalLives,
                showingNoticeRecovery: self.noticeLimitation != nil,
                presentedPaneIsJournal: self.phoneJournal.isOpen
            )
            switch PhoneJournalSheetHandoff.sourcesDecision(isPhoneShell: self.isPhoneShell, activeSheet: active) {
            case .presentJournalNow:
                self.pendingJournalHandoff = nil
                self.showingJournalLives = false
                self.presentedPane = nil
                self.noticeLimitation = nil
                self.showingSources = true
            case .dismissSheetFirst(let sheet):
                self.pendingJournalHandoff = .sources
                self.dismissSheetForJournalHandoff(sheet)
            }
        case .observerActivityRearm:
            self.pendingJournalHandoff = nil
            self.showingSources = false
            self.showingJournalLives = false
            self.closePhoneJournal(fromUserAction: false, animated: false)
            self.presentedPane = nil
            self.noticeLimitation = nil
            self.pendingRoute.route = nil
            Task { @MainActor in
                await self.observerManager.rearmLiveActivity()
            }
        case .journal:
            self.openPendingNotice()
        }
    }
}

private extension SourceState {
    var showsSourcesBadge: Bool {
        switch self {
        case .enrolling, .active, .needsAttention:
            true
        case .off, .readyToSetUp, .checking, .paused:
            false
        }
    }
}

private struct ShelfHitStrip: View {
    let onOpen: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 20)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 20)
                    .onEnded { value in
                        if value.translation.width > 40 {
                            self.onOpen()
                        }
                    }
            )
            .accessibilityHidden(true)
            .accessibilityIdentifier("shell.hitStrip")
    }
}

@Observable
final class AccessibilityCrossFadePreference {
    private(set) var prefersCrossFadeTransitions = UIAccessibility.prefersCrossFadeTransitions

    func observe() async {
        self.prefersCrossFadeTransitions = UIAccessibility.prefersCrossFadeTransitions
        let notifications = NotificationCenter.default.notifications(
            named: UIAccessibility.prefersCrossFadeTransitionsStatusDidChange
        )
        for await _ in notifications {
            self.prefersCrossFadeTransitions = UIAccessibility.prefersCrossFadeTransitions
        }
    }
}

/// Wires the shell to the tile opener. Split out of `body`, whose chain is already as long as
/// the type-checker takes.
private struct WebTileShellHooks: ViewModifier {
    let nav: ShellNavModel
    let install: () -> Void
    let shown: () -> Void
    let lastUsed: () -> Void

    func body(content: Content) -> some View {
        content
            .background { WindowUseReader { WebTileOpener.shared.use(nav) } }
            .onAppear {
                install()
                // A link that opened a tile before the shell was up.
                shown()
            }
            // The link itself is taken above the windows. Only the one it came to gets it.
            .onOpenURL { _ in WebTileOpener.shared.use(nav) }
            .onChange(of: WebTileOpener.shared.isLastUsed(nav)) { _, isLast in if isLast { lastUsed() } }
            .onChange(of: WebTileOpener.shared.shown) { _, _ in shown() }
    }
}

private struct UnpairedDefaultPaneObserver: ViewModifier {
    private struct Inputs: Equatable {
        let isPaired: Bool
        let hasWaitingMemories: Bool
        let paneRootIsNil: Bool
        let paneStackIsEmpty: Bool
        let pairFlowPresent: Bool
        let hasActiveSetupModal: Bool
    }

    let isPaired: Bool
    let hasWaitingMemories: Bool
    let paneRootIsNil: Bool
    let paneStackIsEmpty: Bool
    let pairFlowPresent: Bool
    let hasActiveSetupModal: Bool
    let onUpdate: @MainActor (Bool, Bool, Bool) -> Void

    func body(content: Content) -> some View {
        content.onChange(
            of: Inputs(
                isPaired: self.isPaired,
                hasWaitingMemories: self.hasWaitingMemories,
                paneRootIsNil: self.paneRootIsNil,
                paneStackIsEmpty: self.paneStackIsEmpty,
                pairFlowPresent: self.pairFlowPresent,
                hasActiveSetupModal: self.hasActiveSetupModal
            ),
            initial: true
        ) { _, next in
            self.onUpdate(next.isPaired, next.hasWaitingMemories, next.pairFlowPresent)
        }
    }
}
