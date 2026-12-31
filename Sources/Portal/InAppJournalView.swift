// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneSPL
import SwiftUI
import WebKit

/// The journal deliberately uses `WKWebView`'s delegate surface rather than
/// SwiftUI `WebView`/`WebPage`: each load returns a stable `WKNavigation`
/// identity and WebKit reports provisional failures, post-commit failures, and
/// content-process termination directly. The SwiftUI API's global navigation
/// sequence cannot correlate those events to an individual load.
struct JournalWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: Int
    var navigationToken: Int = 0
    /// The paired journal; its pages live in that pairing's own data store.
    var journalInstanceID: String? = nil
    let pairingOwnerID: UUID?
    let reconnectLocation: JournalWebReconnectLocation
    @Binding var loadState: JournalWebPresentation.LoadState
    let diagnosticLog: DiagnosticLog
    var admission: DashboardAdmission? = nil
    /// A record that a tile opened, on top of that tile. Using it counts as using the tile.
    var isOverTile = false
    /// The app's import queue, offered to the journal's own pages; `nil` offers nothing.
    var importIntake: (any JournalImportIntake)? = nil
    /// The app's native export download manager; `nil` leaves `/app/export/` without native save.
    var exportTransferManager: JournalExportTransferManager? = nil
    var exportLiveBaseURL: (@MainActor () -> URL?)? = nil
    var exportTransportKind: (@MainActor () -> String?)? = nil
    var localeLanguage: @Sendable () -> String = { AppStrings.language }
    var noticeScript: String? = nil
    var noticeResignScript: String? = nil
    var onNoticeSelection: (@MainActor (NoticeSelection) -> Bool)? = nil
    var onNoticePageFailed: (@MainActor () -> Void)? = nil
    var onNoticePageLoaded: (@MainActor () -> Void)? = nil
    var onNoticePageLeft: (@MainActor () -> Void)? = nil
    var expectedNoticePath: String? = nil
    /// True only while a matching item tap is the trusted page. A cover does not watch.
    var watchNoticeSelection: Bool = false
    var tilesAvailable: Bool = false
    var needsTilesRecheck: Bool = false
    var tilesAvailableProvider: (@MainActor () -> Bool)? = nil
    var onTilesRouteVisit: (@MainActor () -> Void)? = nil
    var tileDismissCount: Int = 0
    var canRefreshTilesOnDismiss: Bool = true
    /// Whether the journal is within reach. `nil` offers the page no handshake.
    var isJournalReachable: Bool? = nil
    /// Asks for the journal's connection on behalf of a page that is stuck. True if it helped.
    var wakeConnection: (@MainActor () -> Bool)? = nil
    /// Holds what outlasts this view. Without one the page ends with the view.
    var keeper: JournalPageKeeper? = nil
    /// A page opened for one errand, such as a shared-space invite, isn't there next time.
    var isKeepable: Bool = true
    /// Only here so a view that lost its page to another looks again when it is put away.
    var vacancies: Int = 0

    /// Stable identity keyed on origin + journal instance so navigating between paths on the
    /// same journal (e.g. `/app/import/` -> `/app/import/<id>`) reuses the existing `WKWebView`
    /// in place instead of destroying and recreating it.
    nonisolated static func webViewIdentity(for url: URL, journalInstanceID: String?) -> String {
        let origin = JournalWebNavigationPolicy.authority(for: url)
            .map { "\($0.scheme)://\($0.host):\($0.port)" } ?? url.absoluteString
        let instance = journalInstanceID ?? ""
        return "\(origin)|\(instance)"
    }

    private var identity: JournalPageKeeper.Identity {
        .init(
            web: Self.webViewIdentity(for: self.url, journalInstanceID: self.journalInstanceID),
            journal: self.journalInstanceID,
            ownerID: self.pairingOwnerID
        )
    }

    func makeCoordinator() -> Coordinator {
        if let kept = self.keeper?.take(for: self.identity) { return kept.coordinator }
        let setState: @MainActor (JournalWebPresentation.LoadState) -> Void
        if let keeper = self.keeper {
            // The keeper outlasts this view, and the binding may not.
            setState = { [weak keeper] state in keeper?.loadState = state }
        } else {
            let loadState = self.$loadState
            setState = { state in loadState.wrappedValue = state }
        }
        let coordinator = Coordinator(
            diagnosticLog: self.diagnosticLog,
            reconnectLocation: self.reconnectLocation,
            localeLanguage: self.localeLanguage,
            setState: setState
        )
        coordinator.keeper = self.keeper
        return coordinator
    }

    func makeUIView(context: Context) -> JournalWebContainer {
        let container = JournalWebContainer()
        container.isBehindCover = context.environment.isBehindCover
        container.isUnderPage = context.environment.isUnderPage
        container.isBehindLock = context.environment.isBehindLock
        let pullBridge = context.environment.phoneJournalPullBridge
        pullBridge?.isDocumentFile = { [weak coordinator = context.coordinator] in
            coordinator?.documentIsFile == true
        }
        container.pullBridge = pullBridge
        if self.showKeptPage(in: container, coordinator: context.coordinator) { return container }
        // The page before this one may have ended by no doing of the owner's.
        let place = self.keeper?.takeLeftPlace(for: self.identity, url: self.url)
        let webView = self.makeWebView(coordinator: context.coordinator, visibility: .visible, at: place)
        container.show(webView)
        self.keeper?.note(.init(webView: webView, coordinator: context.coordinator, identity: self.identity))
        if let place { self.keeper?.reopen(at: place) }
        self.keeper?.show(in: container)
        return container
    }

    /// Puts the page this scene already has into this view, as it was left.
    private func showKeptPage(in container: JournalWebContainer, coordinator: Coordinator) -> Bool {
        guard let keeper = self.keeper, let kept = keeper.take(for: self.identity),
              kept.coordinator === coordinator else { return false }
        container.show(kept.webView)
        keeper.show(in: container)
        _ = self.reconnectLocation.attach(kept.webView, of: kept.coordinator, entryURL: self.url, ownerID: self.pairingOwnerID)
        let wouldLoad = coordinator.wouldLoad(
            url: self.url,
            reloadToken: self.reloadToken &+ coordinator.tileDismissReloadOffset,
            navigationToken: self.navigationToken
        )
        if keeper.returnToScreen(kept, for: self.url, wouldLoad: wouldLoad) {
            coordinator.stayPut(
                url: self.url,
                reloadToken: self.reloadToken,
                navigationToken: self.navigationToken,
                tileDismissCount: self.tileDismissCount
            )
        }
        return true
    }

    /// Opens this page with nobody looking, and leaves it with the keeper for the next open. It
    /// goes no further once `isCurrent` says the connection it was meant for is another one.
    func prepare(_ preparation: JournalPreparation, size: CGSize, isCurrent: @escaping @MainActor () -> Bool) {
        guard let keeper = self.keeper, keeper.page == nil, !keeper.hasLeftPlace else { return }
        let coordinator = self.makeCoordinator()
        coordinator.isUnseen = true
        coordinator.isStillCurrent = isCurrent
        let webView = self.makeWebView(coordinator: coordinator, visibility: .preparing, at: nil)
        webView.frame = CGRect(origin: .zero, size: size)
        keeper.prepare(
            .init(webView: webView, coordinator: coordinator, identity: self.identity),
            start: .init(at: preparation.now(), now: preparation.now),
            settleLimit: preparation.settleLimit,
            unusedLimit: preparation.unusedLimit
        )
    }

    private func makeWebView(
        coordinator: Coordinator,
        visibility: JournalContinuity.Visibility,
        at place: JournalPagePlace?
    ) -> WKWebView {
        let configuration = JournalWebHostContractConfiguration.make(diagnosticLog: self.diagnosticLog)
        if let journalInstanceID, !journalInstanceID.isEmpty {
            configuration.websiteDataStore = JournalWebDataStore.store(for: journalInstanceID)
        }
        if let authority = JournalWebNavigationPolicy.authority(for: self.url),
           let localeScript = JournalRequestLocale.fetchLocaleScript(
               origin: "\(authority.scheme)://\(authority.host):\(authority.port)",
               language: self.localeLanguage()
           ) {
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: localeScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }
        // Once per web view, before page code. Idle only: a later publish carries a live id.
        if let idle = NoticeRecovery.script(for: .idle) {
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: idle,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }
        let importHost = JournalImportHost(
            entryURL: self.url,
            intake: self.importIntake,
            exportTransferManager: self.exportTransferManager,
            exportLiveBaseURL: self.exportLiveBaseURL,
            exportTransportKind: self.exportTransportKind
        )
        importHost?.dashboard = self.admission
        importHost?.backContract = self.isOverTile ? nil : .packaged()
        if let tilesAvailableProvider = self.tilesAvailableProvider {
            importHost?.tilesAvailable = tilesAvailableProvider
        }
        importHost?.continuity = self.isJournalReachable.map {
            JournalContinuity(visibility: visibility, availability: $0 ? .available : .unavailable)
        }
        let continuity = importHost?.continuity
        importHost?.install(in: configuration.userContentController)
        let placeReader = JournalPlaceReader()
        placeReader.install(in: configuration.userContentController)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        NoticeJournalSurface.attach(webView, admission: self.admission)
        if self.isOverTile { WebTileInputWatch.shared.watch(webView) }
        importHost?.attach(to: webView)
        placeReader.attach(to: webView)
        placeReader.isAllowed = { [weak keeper = self.keeper, weak webView] in
            guard let keeper, let webView else { return false }
            return keeper.mayNotePlace(of: webView)
        }
        coordinator.placeReader = placeReader
        continuity?.onSettled = { [weak keeper = self.keeper, weak webView] state, answers in
            guard let webView else { return }
            keeper?.pageSettled(state, answers: answers, from: webView)
        }
        let wakeConnection = self.wakeConnection
        continuity?.onWake = { [weak webView] reason in
            switch reason {
            case .blocked:
                // The page is told on its own when the connection is back.
                return .init(accepted: wakeConnection?() ?? false, restored: false)
            case .refused:
                guard let webView else { return .init(accepted: false, restored: false) }
                let isRestored = await JournalPageFence.shared.restoreCookie(of: webView)
                return .init(accepted: isRestored, restored: isRestored)
            }
        }
        importHost?.onNoticeSelection = { [weak coordinator, weak webView] selection, visibleID in
            guard let coordinator, let webView else { return }
            coordinator.handleNoticeSelection(selection, visibleID: visibleID, in: webView)
        }
        coordinator.importHost = importHost
        importHost?.returnForPIN = { [weak coordinator] in coordinator?.keeper?.loadForPIN() }
        coordinator.lastTilesAvailable = self.tilesAvailable
        coordinator.needsTilesRecheck = self.needsTilesRecheck
        coordinator.onTilesRouteVisit = self.onTilesRouteVisit
        coordinator.lastTileDismissCount = self.tileDismissCount
        coordinator.panels.didPresent = { [weak importHost] in importHost?.updatePanelCover() }
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = false
        coordinator.observeForeground(of: webView)
        coordinator.observeURL(of: webView)
        if self.url.host == "127.0.0.1", let port = self.url.port {
            JournalPageFence.shared.add(webView, port: port, handlers: .init(
                isLoading: { [weak coordinator] in coordinator?.isLoadingPage == true },
                reload: { [weak keeper = self.keeper] in
                    keeper?.loadState = .loading
                    keeper?.reloadToken += 1
                },
                reloadInPlace: { [weak webView, weak keeper = self.keeper] in
                    if let webView { keeper?.reloadInPlace(webView) }
                },
                retire: { [weak webView, weak coordinator, weak keeper = self.keeper] in
                    guard let webView, let coordinator, !coordinator.isTornDown else { return }
                    Self.end(webView, coordinator: coordinator)
                    keeper?.pageEnded(webView)
                },
                keepPlace: { [weak webView, weak keeper = self.keeper] in
                    if let webView { keeper?.keepPlace(of: webView) }
                }
            ))
        }
        var resumeURL = self.reconnectLocation.attach(webView, of: coordinator, entryURL: self.url, ownerID: self.pairingOwnerID)
        // Words still being typed go back to an empty Search, not to the results of an earlier one.
        if let place, resumeURL == nil || place.mark?.draft != nil { resumeURL = place.address(on: self.url) }
        coordinator.requestLoad(
            url: self.url,
            reloadToken: self.reloadToken,
            navigationToken: self.navigationToken,
            webView: webView,
            resumeURL: resumeURL
        )
        return webView
    }

    func updateUIView(_ container: JournalWebContainer, context: Context) {
        container.isBehindCover = context.environment.isBehindCover
        // What the journal was asking can't be answered under a page, or covered with its lock.
        if context.environment.isUnderPage, !container.isUnderPage { context.coordinator.panels.dismiss() }
        container.isUnderPage = context.environment.isUnderPage
        container.isBehindLock = context.environment.isBehindLock
        let pullBridge = context.environment.phoneJournalPullBridge
        pullBridge?.isDocumentFile = { [weak coordinator = context.coordinator] in
            coordinator?.documentIsFile == true
        }
        container.pullBridge = pullBridge
        if self.keeper?.isClosing == true { return }
        if container.webView == nil, self.keeper?.hasHiddenPage == true {
            _ = self.showKeptPage(in: container, coordinator: context.coordinator)
        }
        // Another view is showing the page.
        guard let uiView = container.webView else { return }
        context.coordinator.isKeepable = self.isKeepable
        NoticeJournalSurface.attach(uiView, admission: self.admission)
        self.reconnectLocation.updateEntry(self.url, ownerID: self.pairingOwnerID)
        context.coordinator.noticeScript = self.noticeScript
        context.coordinator.noticeResignScript = self.noticeResignScript
        context.coordinator.onNoticeSelection = self.onNoticeSelection
        context.coordinator.onNoticePageFailed = self.onNoticePageFailed
        context.coordinator.onNoticePageLoaded = self.onNoticePageLoaded
        context.coordinator.onNoticePageLeft = self.onNoticePageLeft
        context.coordinator.setExpectedNoticePath(self.expectedNoticePath)
        context.coordinator.watchNoticeSelection = self.watchNoticeSelection
        context.coordinator.needsTilesRecheck = self.needsTilesRecheck
        context.coordinator.onTilesRouteVisit = self.onTilesRouteVisit
        if let isJournalReachable = self.isJournalReachable {
            context.coordinator.importHost?.continuity?.note(availability: isJournalReachable ? .available : .unavailable)
        }
        if context.coordinator.lastTilesAvailable != self.tilesAvailable {
            context.coordinator.lastTilesAvailable = self.tilesAvailable
            context.coordinator.importHost?.syncTilesAvailability()
        }
        let currentURL = uiView.backForwardList.currentItem?.url ?? uiView.url
        let dismissedTiles = context.coordinator.noteTileDismissIfNeeded(
            count: self.tileDismissCount,
            canRefresh: self.canRefreshTilesOnDismiss && context.coordinator.existingSessionIsLoaded,
            entryURL: self.url,
            navigationToken: self.navigationToken,
            currentURL: currentURL
        )
        context.coordinator.requestLoad(
            url: self.url,
            reloadToken: self.reloadToken &+ context.coordinator.tileDismissReloadOffset,
            navigationToken: self.navigationToken,
            webView: uiView,
            resumeURL: dismissedTiles ? currentURL : context.coordinator.rebuildAddress(
                for: self.url, navigationToken: self.navigationToken, hasAddress: currentURL != nil
            )
        )
        context.coordinator.publishNotice(in: uiView, force: false)
    }

    static func dismantleUIView(_ container: JournalWebContainer, coordinator: Coordinator) {
        // Another view may have taken the page already.
        guard let webView = container.webView else { return }
        if coordinator.keeper?.keep(webView, canReturn: coordinator.isKeepable) == true { return }
        // The fence may have ended it already.
        if !coordinator.isTornDown { self.end(webView, coordinator: coordinator) }
        JournalPageFence.shared.finish(webView)
    }

    private static func end(_ uiView: WKWebView, coordinator: Coordinator) {
        NoticeJournalSurface.detach(uiView)
        if let script = coordinator.noticeResignScript {
            uiView.evaluateJavaScript(script, completionHandler: nil)
        }
        coordinator.reconnectLocation?.detach(uiView)
        // Items the page queued stay in the app's queue and keep going to the journal.
        coordinator.importHost?.teardown(controller: uiView.configuration.userContentController)
        coordinator.importHost = nil
        coordinator.teardown()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
    }

    nonisolated final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, @unchecked Sendable {
        private let setState: @MainActor (JournalWebPresentation.LoadState) -> Void
        private let diagnosticLog: DiagnosticLog
        private let localeLanguage: @Sendable () -> String
        let reconnectLocation: JournalWebReconnectLocation?
        @MainActor private var session: JournalWebNavigationSession?
        @MainActor private var activationRouter: JournalWebActivationRouter?
        @MainActor private var latestLoad: (url: URL, reloadToken: Int, navigationToken: Int)?
        /// The last open whose page has arrived.
        @MainActor private var arrivedNavigationToken: Int?
        @MainActor private(set) var isTornDown = false
        @MainActor private var foregroundObserver: (any NSObjectProtocol)?
        @MainActor private var urlObservation: NSKeyValueObservation?
        @MainActor var importHost: JournalImportHost?
        @MainActor var placeReader: JournalPlaceReader?
        @MainActor weak var keeper: JournalPageKeeper?
        @MainActor var isKeepable = true
        /// Opened before the owner asked. It may load itself and nothing else.
        @MainActor var isUnseen = false
        /// Nobody has asked for the page yet, or the owner has closed it or left the app. It opens
        /// nothing outside itself.
        @MainActor private var isOutOfSight: Bool { self.isUnseen || self.importHost?.continuity?.visibility == .hidden }
        /// Whether the document on screen is one that says when it is ready to be seen. Nil while
        /// there is none.
        @MainActor private(set) var documentTakesPart: Bool?
        /// False for a picture or another file, opened in the place of the journal's page, and for
        /// the link's word that it can't reach the journal. Neither has a lock.
        @MainActor private(set) var documentIsPage = true
        @MainActor private(set) var documentIsFile = false
        /// The journal itself refused this document. The bridge's own refusal never becomes one.
        @MainActor private(set) var documentIsRefused = false
        /// The files opened so far. The app never goes back to one by itself, because a file can't
        /// ask for a PIN.
        @MainActor private var openedFiles: Set<URL> = []
        /// What the journal has just answered with. A download never becomes the document.
        @MainActor private var nextDocument: JournalPreparation.Answer?
        @MainActor private var dashboardNavigation: WKNavigation?
        /// Whether the connection an unseen page was meant for is still the one in use.
        @MainActor var isStillCurrent: @MainActor () -> Bool = { true }
        @MainActor var noticeScript: String?
        @MainActor var noticeResignScript: String?
        @MainActor var onNoticeSelection: ((NoticeSelection) -> Bool)?
        @MainActor var onNoticePageFailed: (() -> Void)?
        @MainActor var onNoticePageLoaded: (() -> Void)?
        @MainActor var onNoticePageLeft: (() -> Void)?
        @MainActor var expectedNoticePath: String?
        @MainActor private weak var boundWebView: WKWebView?
        @MainActor private var lastNoticeScript: String?
        @MainActor var watchNoticeSelection = false
        /// Set only once a finished document is somewhere other than the chosen notice.
        /// An address that has not arrived yet is not a departure.
        @MainActor private var noticePageDeparted = false
        @MainActor private var noticePageArrived = false
        @MainActor var lastTilesAvailable = false
        @MainActor var needsTilesRecheck = false
        @MainActor var onTilesRouteVisit: (() -> Void)?
        @MainActor var lastTileDismissCount: Int?
        @MainActor private(set) var tileDismissReloadOffset = 0

        @MainActor
        @discardableResult
        func noteTileDismissIfNeeded(
            count: Int,
            canRefresh: Bool,
            entryURL: URL,
            navigationToken: Int = 0,
            currentURL: URL?
        ) -> Bool {
            let previous = self.lastTileDismissCount
            self.lastTileDismissCount = count
            guard !self.isTornDown,
                  let previous,
                  count != previous,
                  canRefresh,
                  self.latestLoad?.url == entryURL,
                  self.latestLoad?.navigationToken == navigationToken,
                  let currentURL,
                  currentURL.user == nil,
                  currentURL.password == nil,
                  Self.isTilesRoutePath(currentURL.path),
                  let entryOrigin = JournalWebNavigationPolicy.authority(for: entryURL),
                  JournalWebNavigationPolicy.authority(for: currentURL) == entryOrigin
            else { return false }
            self.tileDismissReloadOffset &+= 1
            return true
        }

        nonisolated static func isTilesRoutePath(_ path: String) -> Bool {
            path == "/app/tiles" || path.hasPrefix("/app/tiles/")
        }

        @MainActor
        func noteTilesRouteVisitIfNeeded(path: String) {
            guard !self.isTornDown, Self.isTilesRoutePath(path), self.needsTilesRecheck else { return }
            self.onTilesRouteVisit?()
        }

        @MainActor
        func setExpectedNoticePath(_ path: String?) {
            guard path != self.expectedNoticePath else { return }
            self.expectedNoticePath = path
            self.noticePageArrived = false
            self.noticePageDeparted = false
        }

        init(
            diagnosticLog: DiagnosticLog,
            reconnectLocation: JournalWebReconnectLocation? = nil,
            localeLanguage: @escaping @Sendable () -> String = { AppStrings.language },
            setState: @escaping @MainActor (JournalWebPresentation.LoadState) -> Void,
            opener: @escaping JournalWebActivationRouter.Opener = JournalSystemOpen.live
        ) {
            self.diagnosticLog = diagnosticLog
            self.reconnectLocation = reconnectLocation
            self.localeLanguage = localeLanguage
            self.setState = setState
            self.opener = opener
        }

        private let opener: JournalWebActivationRouter.Opener
        let panels = JournalWebPanels()

        /// A kept page is back on screen. The address this open names is where the page counts as
        /// being, so nothing is loaded.
        @MainActor
        func stayPut(url: URL, reloadToken: Int, navigationToken: Int, tileDismissCount: Int) {
            self.lastTileDismissCount = tileDismissCount
            self.latestLoad = (url, reloadToken &+ self.tileDismissReloadOffset, navigationToken)
            self.arrivedNavigationToken = navigationToken
        }

        /// Where a page that lost its process goes, unless this open has since named another place.
        /// Nil leaves it to the address WebKit still has for the page, as on any other reload.
        /// Words still being typed go back to an empty Search, not to the results of an earlier one.
        @MainActor
        func rebuildAddress(for url: URL, navigationToken: Int, hasAddress: Bool) -> URL? {
            guard let rebuild = self.keeper?.rebuild, rebuild.hasStarted,
                  self.latestLoad?.url == url, self.latestLoad?.navigationToken == navigationToken else { return nil }
            if rebuild.startsOver { return url }
            return hasAddress && rebuild.place?.mark?.draft == nil ? nil : rebuild.place?.address(on: url)
        }

        /// Whether asking for this now would load something.
        @MainActor
        func wouldLoad(url: URL, reloadToken: Int, navigationToken: Int) -> Bool {
            self.latestLoad?.url != url
                || self.latestLoad?.reloadToken != reloadToken
                || self.latestLoad?.navigationToken != navigationToken
        }

        /// The view has gone and the page stays. Ends what belonged to the view: open panels, a
        /// web sign-in, the notice on screen and everything that reached back into that view.
        @MainActor
        func presentationEnded(of webView: WKWebView) {
            if let script = self.noticeResignScript {
                webView.evaluateJavaScript(script, completionHandler: nil)
            }
            self.lastNoticeScript = nil
            self.noticeScript = nil
            self.noticeResignScript = nil
            self.onNoticeSelection = nil
            self.onNoticePageFailed = nil
            self.onNoticePageLoaded = nil
            self.onNoticePageLeft = nil
            self.onTilesRouteVisit = nil
            self.watchNoticeSelection = false
            self.panels.dismiss()
            self.importHost?.presentationEnded()
            NoticeJournalSurface.detach(webView)
            self.reconnectLocation?.detach(webView)
        }

        /// Every programmatic load first sets the loopback capability cookie in
        /// this web view's store and waits for it, so the load and every request
        /// its page makes carry it. Re-setting per load, not once, recovers a
        /// cookie lost with the WebKit network process on the next reload.
        @MainActor
        func requestLoad(
            url: URL,
            reloadToken: Int,
            navigationToken: Int = 0,
            webView: WKWebView,
            resumeURL: URL? = nil
        ) {
            guard !self.isTornDown,
                  self.wouldLoad(url: url, reloadToken: reloadToken, navigationToken: navigationToken)
            else { return }
            let previousLoad = self.latestLoad
            let previousReloadToken = previousLoad?.reloadToken
            self.latestLoad = (url, reloadToken, navigationToken)
            let targetURL = resumeURL
                ?? Self.retryPreservedURL(
                    entryURL: url,
                    previousLoad: previousLoad,
                    reloadToken: reloadToken,
                    navigationToken: navigationToken,
                    // Until an open has arrived, the page there is still the one before it.
                    currentHistoryURL: self.arrivedNavigationToken == previousLoad?.navigationToken
                        ? webView.backForwardList.currentItem.map(\.url).flatMap { self.isOpenedFile($0) ? nil : $0 } : nil
                )
                ?? url
            Task { @MainActor [weak self, weak webView] in
                if targetURL.host == "127.0.0.1", let webView {
                    let fence = JournalPageFence.shared
                    await fence.prepare()
                    repeat {
                        guard await fence.waitUntilOpen(webView) else { return }
                        await fence.writeCookieIfOpen(webView)
                    } while fence.isBlocked(webView)
                }
                // A newer load or a teardown may have arrived while the cookie
                // was being set; only the latest request proceeds.
                guard let self, let webView, !self.isTornDown,
                      self.latestLoad?.url == url,
                      self.latestLoad?.reloadToken == reloadToken,
                      self.latestLoad?.navigationToken == navigationToken
                else { return }
                if self.isUnseen, !self.isStillCurrent() {
                    self.keeper?.dropHiddenPage(webView, because: "connection-changed")
                    return
                }

                // When the reused WKWebView is already loaded on the exact same document
                // (`webView.url`, not merely `latestLoad`) and only the `#fragment` changed,
                // apply it via JS so `hashchange` fires without stranding the loading veil.
                if previousReloadToken == reloadToken,
                   let existing = self.existingSession,
                   existing.isLoaded,
                   JournalWebNavigationPolicy.isSameDocumentFragmentNavigation(from: webView.url, to: targetURL),
                   let fragment = targetURL.fragment,
                   let script = Self.sameDocumentFragmentScript(
                       currentFragment: webView.url?.fragment,
                       targetFragment: fragment
                   )
                {
                    let applied = await Self.applyFragmentScript(script, in: webView)
                    guard !self.isTornDown,
                          self.latestLoad?.url == url,
                          self.latestLoad?.reloadToken == reloadToken,
                          self.latestLoad?.navigationToken == navigationToken
                    else { return }
                    if applied {
                        self.arrivedNavigationToken = navigationToken
                        self.keeper?.pageStayed(in: webView)
                        existing.noteSameDocumentNavigation(
                            url: targetURL,
                            reloadToken: reloadToken,
                            navigationToken: navigationToken
                        )
                        return
                    }
                }

                self.noticePageArrived = false
                self.noticePageDeparted = false
                self.creatingSession(for: webView).requestLoad(
                    url: targetURL,
                    reloadToken: reloadToken,
                    navigationToken: navigationToken
                )
            }
        }

        nonisolated static func retryPreservedURL(
            entryURL: URL,
            previousLoad: (url: URL, reloadToken: Int, navigationToken: Int)?,
            reloadToken: Int,
            navigationToken: Int,
            currentHistoryURL: URL?
        ) -> URL? {
            guard let previousLoad,
                  previousLoad.url == entryURL,
                  previousLoad.navigationToken == navigationToken,
                  previousLoad.reloadToken != reloadToken,
                  let currentHistoryURL,
                  let entryOrigin = JournalWebNavigationPolicy.authority(for: entryURL),
                  JournalWebNavigationPolicy.authority(for: currentHistoryURL) == entryOrigin,
                  currentHistoryURL.user == nil,
                  currentHistoryURL.password == nil
            else { return nil }
            return currentHistoryURL
        }

        private nonisolated static func sameDocumentFragmentScript(
            currentFragment: String?,
            targetFragment: String
        ) -> String? {
            let hashValue = "#\(targetFragment)"
            guard let data = try? JSONEncoder().encode(hashValue),
                  let hashLiteral = String(data: data, encoding: .utf8)
            else { return nil }
            if currentFragment == targetFragment {
                return "window.location.hash = \(hashLiteral); window.dispatchEvent(new HashChangeEvent('hashchange')); true;"
            }
            return "window.location.hash = \(hashLiteral); true;"
        }

        @MainActor
        private static func applyFragmentScript(_ script: String, in webView: WKWebView) async -> Bool {
            await withCheckedContinuation { continuation in
                webView.evaluateJavaScript(script) { _, error in
                    continuation.resume(returning: error == nil)
                }
            }
        }

        /// Re-sets the capability cookie when the app returns to the foreground.
        /// iOS may reclaim the WebKit network process while the app is
        /// suspended, taking the session cookie with it; the page on screen
        /// would then be refused on its next fetch or live-update reconnect.
        @MainActor
        func observeForeground(of webView: WKWebView) {
            self.foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak webView] _ in
                Task { @MainActor in
                    if let webView { await JournalPageFence.shared.writeCookieIfOpen(webView) }
                }
            }
        }

        @MainActor
        func observeURL(of webView: WKWebView) {
            self.urlObservation?.invalidate()
            self.urlObservation = webView.observe(\.url, options: [.new]) { [weak self, weak webView] _, _ in
                Task { @MainActor in
                    guard let self, let webView, !self.isTornDown else { return }
                    let currentPath = webView.url?.path ?? ""
                    NoticeJournalSurface.clearConfirmedVisibleNoticeIDIfDeparted(path: currentPath, for: webView)
                    self.noteObservedURL(path: currentPath, webView: webView)
                    self.noteTilesRouteVisitIfNeeded(path: currentPath)
                }
            }
        }

        @MainActor
        func teardown() {
            if let foregroundObserver = self.foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
                self.foregroundObserver = nil
            }
            self.urlObservation?.invalidate()
            self.urlObservation = nil
            self.placeReader?.teardown()
            self.placeReader = nil
            self.boundWebView = nil
            self.noticePageDeparted = true
            self.isTornDown = true
            self.onTilesRouteVisit = nil
            self.panels.teardown()
            self.activationRouter?.teardown()
            self.activationRouter = nil
            self.session?.teardown()
            self.session = nil
        }

        @MainActor
        private func creatingSession(for webView: WKWebView) -> JournalWebNavigationSession {
            if let session = self.session {
                return session
            }
            let session = JournalWebNavigationSession(
                restoreLoopbackCookie: { [weak webView] in
                    if let webView { await JournalPageFence.shared.writeCookieIfOpen(webView) }
                },
                load: { [weak webView] request in
                    webView?.load(request)
                },
                currentURL: { [weak webView] in
                    webView?.url
                },
                setState: self.setState,
                diagnosticLog: self.diagnosticLog,
                localeLanguage: self.localeLanguage
            )
            self.session = session
            let opener = self.opener
            self.activationRouter = JournalWebActivationRouter(session: session, opener: { [weak self] url in
                guard let self, !self.isOutOfSight else { return false }
                return await opener(url)
            })
            return session
        }

        @MainActor
        private var existingSession: JournalWebNavigationSession? {
            self.session
        }

        @MainActor
        private func isInJournal(_ url: URL?) -> Bool {
            guard let url, let entry = self.latestLoad?.url,
                  let origin = JournalWebNavigationPolicy.authority(for: entry) else { return false }
            return JournalWebNavigationPolicy.authority(for: url) == origin
        }

        /// The first load has been handed to WebKit.
        @MainActor
        var hasStartedLoading: Bool { self.session != nil }

        /// A load has been handed to WebKit and has not finished. False for one still waiting to go.
        @MainActor
        var isLoadingPage: Bool {
            self.session.map { !$0.isLoaded } ?? false
        }

        @MainActor
        var existingSessionIsLoaded: Bool {
            self.session?.isLoaded == true
        }

        nonisolated func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            let request = navigationAction.request
            let frame = Self.frame(for: navigationAction.targetFrame)
            let isStep = navigationAction.navigationType == .backForward
            let isReload = navigationAction.navigationType == .reload
            Task { @MainActor in
                if isStep, frame == .main, self.isOpenedFile(request.url) {
                    decisionHandler(.cancel)
                    return
                }
                // A page nobody has asked for yet stays in the journal, and each document it loads
                // is checked when it answers.
                guard !self.isTornDown, !self.isUnseen || frame == .subframe || self.isInJournal(request.url) else {
                    decisionHandler(.cancel)
                    return
                }
                if isReload, frame == .main, JournalPageFence.shared.putOffReload(of: webView) {
                    decisionHandler(.cancel)
                    return
                }
                guard let router = self.activationRouter else {
                    switch frame {
                    case .main, .subframe:
                        decisionHandler(.allow)
                    case .noTarget:
                        decisionHandler(.cancel)
                    }
                    return
                }
                await router.handleNavigationAction(
                    frame: frame,
                    request: request,
                    decisionHandler: decisionHandler
                )
            }
        }

        nonisolated func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
        ) {
            let isMainFrame = navigationResponse.isForMainFrame
            let httpResponse = navigationResponse.response as? HTTPURLResponse
            let httpStatus = httpResponse?.statusCode
            let refusalHeader = httpResponse?.value(forHTTPHeaderField: "X-SPL-Loopback-Refused")
            let responseURL = navigationResponse.response.url
            let answer = JournalPreparation.Answer(navigationResponse.response)
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else {
                    decisionHandler(.cancel)
                    return
                }
                if self.isUnseen, isMainFrame, !answer.isAccepted || !self.isStillCurrent() {
                    decisionHandler(.cancel)
                    self.keeper?.dropAnsweredPage(webView, answer)
                    return
                }
                if isMainFrame { self.nextDocument = answer }
                guard let session = self.session else {
                    decisionHandler(.allow)
                    return
                }
                let snapshot = self.latestLoad
                let decision = session.decideLoopbackResponse(
                    isMainFrame: isMainFrame,
                    httpStatus: httpStatus,
                    refusalHeader: refusalHeader,
                    responseURL: responseURL,
                    stillCurrent: { [weak self] in
                        guard let self, !self.isTornDown else { return false }
                        return (self.latestLoad == nil && snapshot == nil) ||
                            (self.latestLoad?.url == snapshot?.url && self.latestLoad?.reloadToken == snapshot?.reloadToken)
                    }
                )
                decisionHandler(decision == .allow ? .allow : .cancel)
            }
        }

        nonisolated func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            MainActor.assumeIsolated {
                guard !self.isTornDown, !self.isOutOfSight, let router = self.activationRouter else { return nil }
                return router.handleNewWindow(request: navigationAction.request)
            }
        }

        nonisolated func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo
        ) async {
            _ = await self.panels.present(.alert, message: message, over: webView)
        }

        nonisolated func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo
        ) async -> Bool {
            await self.panels.present(.confirm, message: message, over: webView) != .cancelled
        }

        nonisolated func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo
        ) async -> String? {
            switch await self.panels.present(.prompt(defaultText: defaultText), message: prompt, over: webView) {
            case .accepted(let text):
                text ?? ""
            case .cancelled:
                nil
            }
        }

        @MainActor
        func publishNotice(in webView: WKWebView, force: Bool) {
            guard !self.isTornDown else { return }
            guard let script = self.noticeScript else { return }
            guard force || script != self.lastNoticeScript else { return }
            self.lastNoticeScript = script
            self.boundWebView = webView
            webView.evaluateJavaScript(script, completionHandler: nil)
        }

        /// Receives push updates from `JournalImportHost`'s `window.__solstoneNoticeSelection`
        /// property observer (zero polling). Keeps `NoticeJournalSurface` populated from `visibleID`
        /// when the journal clears `__solstoneNoticeSelection` after tap consumption while the notice
        /// remains on screen; clears only when both `selection` and `visibleID` are `nil`.
        @MainActor
        func handleNoticeSelection(
            _ selection: NoticeSelection?,
            visibleID: String? = nil,
            in webView: WKWebView
        ) {
            guard !self.isTornDown else { return }
            let confirmedID = selection?.id ?? visibleID
            if !self.noticePageDeparted, let confirmedID {
                NoticeJournalSurface.setConfirmedVisibleNoticeID(confirmedID, for: webView)
            } else {
                NoticeJournalSurface.clearConfirmedVisibleNoticeID(for: webView)
            }
            if let selection, !self.noticePageDeparted, self.watchNoticeSelection {
                _ = self.onNoticeSelection?(selection)
            }
        }

        @MainActor
        func noteNoticePageFailed(_ error: any Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            self.noticePageDeparted = true
            if let webView = self.boundWebView {
                NoticeJournalSurface.clearConfirmedVisibleNoticeID(for: webView)
            }
            self.onNoticePageFailed?()
        }

        @MainActor
        func noteLeftNoticeIfNeeded(in webView: WKWebView) {
            self.noteDocumentFinished(path: webView.url?.path ?? "", webView: webView)
        }

        @MainActor
        func noteDocumentFinished(path current: String, webView: WKWebView? = nil) {
            guard let expected = self.expectedNoticePath else { return }
            guard !current.isEmpty else { return }
            if NoticeRecovery.pageMatches(current: current, destination: expected) {
                self.noticePageDeparted = false
                self.noticePageArrived = true
                self.onNoticePageLoaded?()
                return
            }
            // A finish while the document is still the previous page is not a departure.
            guard self.noticePageArrived else { return }
            self.noticePageDeparted = true
            if let page = webView ?? self.boundWebView {
                NoticeJournalSurface.clearConfirmedVisibleNoticeID(for: page)
            }
            self.onNoticePageLeft?()
        }

        /// SPA navigation (such as Back to `/app/notifications/`) updates `webView.url`
        /// via `history.pushState` without firing `didFinish`. Mark departure immediately
        /// once the target document has arrived so host intent and visibility cache reset.
        @MainActor
        func noteObservedURL(path current: String, webView: WKWebView? = nil) {
            guard let expected = self.expectedNoticePath, self.noticePageArrived else { return }
            guard !current.isEmpty else { return }
            guard !NoticeRecovery.pageMatches(current: current, destination: expected) else { return }
            guard !self.noticePageDeparted else { return }
            self.noticePageDeparted = true
            if let page = webView ?? self.boundWebView {
                NoticeJournalSurface.clearConfirmedVisibleNoticeID(for: page)
            }
            self.onNoticePageLeft?()
        }

        @MainActor
        func noteWebContentProcessTerminated(in webView: WKWebView) {
            self.lastNoticeScript = nil
            self.noticePageArrived = false
            self.noticePageDeparted = false
            NoticeJournalSurface.clearConfirmedVisibleNoticeID(for: webView)
        }

        private nonisolated static func frame(for targetFrame: WKFrameInfo?) -> JournalWebNavigationPolicy.Frame {
            guard let targetFrame else { return .noTarget }
            return targetFrame.isMainFrame ? .main : .subframe
        }

        nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in
                NoticeJournalSurface.clearConfirmedVisibleNoticeID(for: webView)
                self.dashboardNavigation = navigation
                self.importHost?.dashboardNavigationStarted(
                    fromPage: self.documentIsPage && self.documentTakesPart != nil && !self.isOutOfSight
                )
                self.importHost?.continuityNavigationStarted()
                self.importHost?.backNavigationStarted()
                self.nextDocument = nil
                self.keeper?.loadStarted(in: webView)
                self.existingSession?.didStart(navigation: navigation)
            }
        }

        nonisolated func webView(
            _ webView: WKWebView,
            didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!
        ) {
            Task { @MainActor in
                self.existingSession?.didReceiveServerRedirect(navigation: navigation)
            }
        }

        nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            Task { @MainActor in
                self.existingSession?.didCommit(navigation: navigation)
                self.importHost?.backNavigationStarted()
                self.arrivedNavigationToken = self.latestLoad?.navigationToken
                let file = self.nextDocument?.sandboxedNoteAsset
                self.importHost?.dashboardDocumentCommitted(
                    noteAsset: navigation != nil && navigation === self.dashboardNavigation ? file : nil
                )
                self.documentArrived(in: webView)
                self.keeper?.pageReplaced(in: webView)
                self.importHost?.syncTilesAvailability()
                if let path = webView.url?.path {
                    self.noteTilesRouteVisitIfNeeded(path: path)
                }
            }
        }

        @MainActor
        func isOpenedFile(_ url: URL?) -> Bool {
            Self.withoutFragment(url).map(self.openedFiles.contains) == true
        }

        nonisolated private static func withoutFragment(_ url: URL?) -> URL? {
            guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
            parts.fragment = nil
            return parts.url
        }

        /// A document that takes no part has no lock to be asked about, and the one before it is
        /// gone. If nothing was answered it isn't known which this is, so nothing is assumed.
        @MainActor
        private func documentArrived(in webView: WKWebView) {
            guard let answer = self.nextDocument else {
                self.documentTakesPart = self.documentTakesPart ?? false
                return
            }
            self.nextDocument = nil
            self.documentTakesPart = answer.takesPart
            self.documentIsPage = answer.isPage
            self.documentIsFile = answer.isFile
            self.documentIsRefused = answer.status == 401 || answer.status == 403
            if answer.isFile, let file = Self.withoutFragment(webView.url) { self.openedFiles.insert(file) }
            if !answer.takesPart { self.importHost?.continuity?.documentEnded() }
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                self.existingSession?.didFinish(navigation: navigation)
                if navigation === self.dashboardNavigation {
                    self.importHost?.dashboardNavigationFinished()
                    self.dashboardNavigation = nil
                }
                self.importHost?.continuityNavigationFinished()
                self.importHost?.refreshBackState()
                self.importHost?.syncTilesAvailability()
                self.importHost?.ensureDropInteraction()
                self.publishNotice(in: webView, force: true)
                self.noteLeftNoticeIfNeeded(in: webView)
            }
        }

        nonisolated func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: any Error
        ) {
            Task { @MainActor in
                self.existingSession?.didFail(navigation: navigation, error: error)
                if navigation === self.dashboardNavigation {
                    self.importHost?.dashboardNavigationFinished()
                    self.dashboardNavigation = nil
                }
                self.importHost?.continuityNavigationFinished()
                self.importHost?.refreshBackState()
                self.noteNoticePageFailed(error)
            }
        }

        nonisolated func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: any Error
        ) {
            Task { @MainActor in
                self.existingSession?.didFail(navigation: navigation, error: error)
                if navigation === self.dashboardNavigation {
                    self.dashboardNavigation = nil
                    if self.documentIsFile { self.importHost?.dashboardDocumentCommitted(noteAsset: nil) }
                }
                self.noteNoticePageFailed(error)
            }
        }

        nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            Task { @MainActor in
                self.noteWebContentProcessTerminated(in: webView)
                self.documentTakesPart = nil
                self.documentIsPage = true
                self.documentIsFile = false
                self.documentIsRefused = false
                // Nobody is looking, so nothing is loaded now.
                if self.keeper?.giveUpHiddenPage(webView, because: "process-ended") == true { return }
                let comesBack = self.keeper?.processEnded(webView) == true
                self.importHost?.authHost?.tearDown()
                self.importHost?.dashboardProcessTerminated()
                self.existingSession?.webContentProcessDidTerminate()
                if comesBack {
                    self.keeper?.rebuildPage()
                } else {
                    // Try again then starts from the open's own address, not where this kept happening.
                    self.arrivedNavigationToken = nil
                }
            }
        }
    }
}

/// The open pane owns this location across web view lifetimes. The attachment is
/// weak so it does not keep an old WebKit view alive after the origin changes.
@MainActor
final class JournalWebReconnectLocation {
    private weak var webView: WKWebView?
    private weak var coordinator: JournalWebView.Coordinator?
    private var entryURL: URL?
    private var ownerID: UUID?
    private var lastAddress: URL?

    func attach(_ webView: WKWebView, of coordinator: JournalWebView.Coordinator, entryURL: URL, ownerID: UUID?) -> URL? {
        // SwiftUI can create a replacement before dismantling the old view.
        self.rememberCurrentPage()
        if ownerID == nil || ownerID != self.ownerID || !Self.isSameEntry(entryURL, self.entryURL) {
            self.lastAddress = nil
        }
        self.webView = webView
        self.coordinator = coordinator
        self.entryURL = entryURL
        self.ownerID = ownerID

        guard let lastAddress = self.lastAddress,
              let previous = URLComponents(url: lastAddress, resolvingAgainstBaseURL: false),
              var target = URLComponents(url: entryURL, resolvingAgainstBaseURL: false)
        else { return nil }
        target.percentEncodedPath = previous.percentEncodedPath
        target.percentEncodedQuery = previous.percentEncodedQuery
        target.percentEncodedFragment = previous.percentEncodedFragment
        return target.url
    }

    /// Updates the remembered entry when SwiftUI reuses the same `WKWebView` across
    /// distinct journal paths or `#fragment` deep links.
    func updateEntry(_ entryURL: URL, ownerID: UUID?) {
        if ownerID == nil || ownerID != self.ownerID || !Self.isSameEntry(entryURL, self.entryURL) {
            self.lastAddress = nil
        }
        self.entryURL = entryURL
        self.ownerID = ownerID
    }

    /// A reconnect keeps the owner's place only for the same entry. A social join shares its
    /// path with every other join, and `#guide/<slug>` / `#add` share their document paths,
    /// so query and fragment are both part of the entry identity.
    nonisolated static func isSameEntry(_ entryURL: URL, _ previous: URL?) -> Bool {
        entryURL.path == previous?.path
            && entryURL.query == previous?.query
            && entryURL.fragment == previous?.fragment
    }

    func detach(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        self.rememberCurrentPage()
        self.webView = nil
    }

    func reset() {
        self.webView = nil
        self.entryURL = nil
        self.ownerID = nil
        self.lastAddress = nil
    }

    private func rememberCurrentPage() {
        // The committed history item also tracks history.pushState, replaceState
        // and hash changes, including journal navigation without a document load.
        guard self.ownerID != nil,
              let entryURL = self.entryURL,
              let origin = JournalWebNavigationPolicy.authority(for: entryURL),
              let url = self.webView?.backForwardList.currentItem?.url,
              JournalWebNavigationPolicy.authority(for: url) == origin,
              url.user == nil, url.password == nil
        else { return }
        // A file can't ask for a PIN, so it isn't opened again unasked.
        self.lastAddress = self.coordinator?.isOpenedFile(url) == false ? url : nil
    }
}

nonisolated enum InAppJournalPresentation {
    struct WebMount: Equatable, Hashable {
        let url: URL
        let ownerID: UUID?
        let path: String

        func canWaitForReconnect(confirmed: Bool, ownerID: UUID?, path: String) -> Bool {
            confirmed && ownerID != nil && self.ownerID == ownerID && self.path == path
        }
    }

    enum ActiveMountChangeAction: Equatable, Sendable {
        case keepCurrent
        case mountNew
        case retryCurrent
    }

    static func activeMountChangeAction(
        previousActive: WebMount?,
        nextActive: WebMount?,
        mounted: WebMount?,
        loadState: JournalWebPresentation.LoadState
    ) -> ActiveMountChangeAction {
        guard let nextActive else { return .keepCurrent }
        if nextActive != mounted {
            return .mountNew
        }
        // Same origin returned after a disconnect: if the document never finished
        // loading (for example, it hit -1004 while the previous proxy closed),
        // retry the load against the live proxy instead of leaving an error stuck.
        if previousActive == nil, loadState != .loaded {
            return .retryCurrent
        }
        return .keepCurrent
    }

    enum MountedOverlay: Equatable, Sendable {
        case none
        case loading
        case waiting
        case error(message: String)

        /// Nothing of the page can be seen through it.
        var isOpaque: Bool {
            switch self {
            case .waiting, .error: true
            case .none, .loading: false
            }
        }
    }

    static func mountedOverlay(
        connected: Bool,
        loadState: JournalWebPresentation.LoadState,
        connectionStatus: ConnectionSyncStatus,
        asksToPairAgain: Bool,
        isMomentary: Bool = false
    ) -> MountedOverlay {
        if asksToPairAgain {
            return .waiting
        }
        if connected {
            switch loadState {
            case .loading:
                return .loading
            case .loaded:
                return .none
            case .error(let message):
                return .error(message: message)
            }
        }
        // Keep an already-loaded document visible and interactive across brief reconnects
        // (for example switching to Safari and back while the tunnel wakes up). Cold loads,
        // failed or terminated pages, and sustained offline/unreachable states still wait.
        if loadState == .loaded, isMomentary || !self.isOutOfReach(connectionStatus) {
            return .none
        }
        return .waiting
    }

    static func isOutOfReach(_ status: ConnectionSyncStatus) -> Bool {
        status == .offline || status == .unreachable
    }

    static func waitingForDashboardHandshake(
        hasWebMount: Bool,
        overlay: MountedOverlay
    ) -> Bool {
        guard hasWebMount else { return false }
        switch overlay {
        case .none, .loading:
            return true
        case .waiting, .error:
            return false
        }
    }

    enum Content: Equatable, Sendable {
        case web
        case awaitingMarkConfirmation
        case connectionLost
    }

    static func shouldLoadWebView(journalSendConfirmed: Bool, resolvedURL: URL?) -> Bool {
        journalSendConfirmed && resolvedURL != nil
    }

    static func content(
        journalSendConfirmed: Bool,
        resolvedURL: URL?,
        awaitingMarkConfirmation: Bool,
        status: ConnectionSyncStatus,
        isStalled: Bool
    ) -> Content {
        if self.shouldLoadWebView(journalSendConfirmed: journalSendConfirmed, resolvedURL: resolvedURL) {
            return .web
        }
        if MarkConfirmationDisplay.showsAwaitingWords(
            awaitingMarkConfirmation: awaitingMarkConfirmation,
            status: status,
            isStalled: isStalled
        ) {
            return .awaitingMarkConfirmation
        }
        return .connectionLost
    }
}

struct InAppJournalView: View {
    private struct SocialJoinProbeReadiness: Equatable {
        let isPaired: Bool
        let journalSendConfirmed: Bool
        let localPort: Int?
    }

    var mark: JournalMark? = nil
    var presentation: ShellPanePresentation = .phoneModal
    var path: String = "/"
    var socialJoinRequest: PendingSocialJoinState.OpenRequest? = nil
    var openID: UUID? = nil
    /// Optional shell-owned location tracker so switching between the sheet and
    /// detail pane (such as folding or rotating) resumes on the same journal page.
    var sharedReconnectLocation: JournalWebReconnectLocation? = nil
    /// The scene's page, so closing the journal and opening it again shows the same one.
    var sharedPageKeeper: JournalPageKeeper? = nil
    /// It rests on the right for as long as there is room, and isn't being opened now.
    var rests = false
    /// A record that a tile opened, on top of that tile.
    var isOverTile = false
    /// The invite this was opened with has been accepted, put off or discarded, and the journal is
    /// open at this path.
    var onInviteSettled: ((PendingSocialJoinState.OpenRequest, String) -> Void)? = nil
    /// Set on the one that shows nothing and only opens the page ahead of time.
    var preparation: JournalPreparation? = nil
    @Environment(AppConfig.self) private var appConfig
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @Environment(ConnectionStallMonitor.self) private var connectionStallMonitor
    @Environment(DiagnosticLog.self) private var diagnosticLog
    @Environment(PairFlowRouter.self) private var pairFlowRouter
    @Environment(JournalSendRelease.self) private var journalSendRelease: JournalSendRelease?
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen: PendingJournalOpenState?
    @Environment(PendingSocialJoinState.self) private var pendingSocialJoin: PendingSocialJoinState?
    @Environment(ShareTransferHolder.self) private var shareTransferHolder: ShareTransferHolder?
    @Environment(ForegroundDrainGate.self) private var foregroundDrainGate: ForegroundDrainGate?
    @Environment(JournalExportTransferManager.self) private var journalExportTransferManager: JournalExportTransferManager?
    @Environment(PendingNotificationRouteState.self) private var pendingRoute: PendingNotificationRouteState?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.noticeSceneID) private var noticeSceneID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.paneBesideDeck) private var paneBesideDeck
    @Environment(\.isOnRightSide) private var isOnRightSide
    @Environment(\.phoneJournalBarOwnedByHost) private var phoneJournalBarOwnedByHost
    @Environment(\.dismissPhoneJournalHost) private var dismissPhoneJournalHost
    /// The owner has opened something on top of it.
    @Environment(\.isBehindCover) private var isBehindCover
    @Environment(ShellNavModel.self) private var nav: ShellNavModel?
    @AccessibilityFocusState private var headingFocused: Bool
    /// A lost connection counts as out of reach for a moment before its first retry. Beside Home
    /// the page is always in view, so it waits that long before it is covered.
    private static let outOfReachDelay: Duration = .seconds(1)
    @State private var staysOutOfReach = false
    @State private var ownPageKeeper = JournalPageKeeper()
    @State private var presenterID = UUID()
    @State private var reconnectLocation = JournalWebReconnectLocation()
    @State private var socialJoinGate = SocialJoinGateModel()
    @State private var noticePageLeft = false
    @State private var noticeCoverSceneID = ""
    @State private var journalVisibilityID = UUID()

    private var keeper: JournalPageKeeper { self.sharedPageKeeper ?? self.ownPageKeeper }
    private var dashboard: DashboardAdmission { self.keeper.admission }

    private var effectiveReconnectLocation: JournalWebReconnectLocation {
        self.sharedReconnectLocation ?? self.reconnectLocation
    }

    private var noticeHostState: HostState {
        _ = self.pendingRoute?.noticeRevision
        let pending = self.pendingRoute?.notice
        let claimant = !self.noticeSceneID.isEmpty && self.noticeSceneID == self.pendingRoute?.claimingSceneID()
        let covered = self.dashboard.covered || self.isBehindCover || self.scenePhase != .active
        return NoticeRecovery.hostState(
            pending: pending,
            claimant: claimant,
            covered: covered,
            shellPath: self.path,
            pageLeft: self.noticePageLeft
        )
    }

    private var noticeResignState: HostState {
        // A covered, failed, or disappearing sheet must not keep the notice id.
        .idle
    }

    private var socialJoinOpenKey: SocialJoinGateModel.OpenKey {
        SocialJoinGateModel.OpenKey(
            openID: self.openID,
            path: self.path,
            socialJoinRequestID: self.socialJoinRequest?.id
        )
    }

    private var socialJoinProbeReadiness: SocialJoinProbeReadiness {
        SocialJoinProbeReadiness(
            isPaired: self.appConfig.isPaired,
            journalSendConfirmed: self.appConfig.journalSendConfirmed,
            localPort: self.tunnelManager.activeConnection?.port
        )
    }

    private var displayedSocialJoinPhase: SocialJoinGatePhase {
        if !self.socialJoinGate.isOpen(for: self.socialJoinOpenKey) {
            if SocialJoinGateModel.needsInitialProbe(
                path: self.path,
                socialJoinRequest: self.socialJoinRequest,
                hasHeldInvite: self.pendingSocialJoin?.hasHeldInvite == true && !self.keeper.hasCarriedPage
            ) {
                let mode: SocialJoinProbeMode = self.socialJoinRequest != nil ? .explicitJoin : .normalOpen
                let ref = self.socialJoinRequest?.spaceRef ?? ""
                return self.tunnelManager.activeConnection?.port != nil
                    ? .probingInitial(mode: mode, spaceRef: ref)
                    : .waitingForConnection(mode: mode, spaceRef: ref)
            }
            return .loadWeb(path: self.path)
        }
        return self.socialJoinGate.phase
    }

    private var effectiveWebPath: String? {
        self.displayedSocialJoinPhase.webPath
    }

    private var activeExplicitJoinSpaceRef: String? {
        self.socialJoinGate.phase.activeExplicitJoinSpaceRef ?? self.socialJoinRequest?.spaceRef
    }

    private var resolvedURL: URL? {
        guard let effectiveWebPath = self.effectiveWebPath else { return nil }
        return JournalWebPresentation.resolvedURL(
            activeLocalPort: self.tunnelManager.activeConnection?.port,
            path: effectiveWebPath
        )
    }

    private var pairingOwnerID: UUID? { self.appConfig.store.snapshot().deviceOwnerID }

    private var activeWebMount: InAppJournalPresentation.WebMount? {
        guard self.appConfig.isPaired,
              self.appConfig.journalSendConfirmed,
              let effectiveWebPath = self.effectiveWebPath,
              let url = self.resolvedURL
        else { return nil }
        return .init(url: url, ownerID: self.pairingOwnerID, path: effectiveWebPath)
    }

    private var webMount: InAppJournalPresentation.WebMount? {
        if let activeWebMount = self.activeWebMount { return activeWebMount }
        guard let effectiveWebPath = self.effectiveWebPath,
              let previousWebMount = self.keeper.previousWebMount,
              previousWebMount.canWaitForReconnect(
                confirmed: self.appConfig.journalSendConfirmed,
                ownerID: self.pairingOwnerID,
                path: effectiveWebPath
              ) else { return nil }
        return previousWebMount
    }

    private var importIntake: (any JournalImportIntake)? {
        guard let holder = self.shareTransferHolder, let gate = self.foregroundDrainGate else { return nil }
        return JournalImportQueueIntake(holder: holder, drainGate: gate)
    }

    private var journalIdentity: JournalIdentity {
        JournalIdentity.select(
            isPaired: self.appConfig.isPaired,
            sendConfirmed: self.appConfig.journalSendConfirmed,
            mark: self.mark
        )
    }

    private var headingString: String {
        self.journalIdentity.title
    }

    /// Beside Home the pill already shows the mark, so a bar repeating it above the
    /// journal is only lost height. Without Home, or above another page, the bar stays:
    /// it carries the way back.
    private var hidesBar: Bool {
        self.paneBesideDeck && self.appConfig.isPaired
    }

    @ViewBuilder
    var body: some View {
        if let preparation = self.preparation {
            GeometryReader { proxy in
                Color.clear.modifier(self.preparing(preparation, size: preparation.paneSize ?? proxy.size))
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        } else if self.presentation.isPhoneModal {
            NavigationStack {
                self.paneContent
            }
            // A tile opened from this journal's dashboard comes up over this sheet.
            .modifier(WebTileCoverHost())
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) {
                self.dismiss()
            }
            .containerShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            self.paneContent
        }
    }

    private var isShowingMountedWeb: Bool {
        self.appConfig.isPaired
            && self.appConfig.journalSendConfirmed
            && self.webMount != nil
    }

    private var isOutOfReach: Bool {
        InAppJournalPresentation.isOutOfReach(self.connectionSyncModel.status)
    }

    private var mountedOverlay: InAppJournalPresentation.MountedOverlay {
        InAppJournalPresentation.mountedOverlay(
            connected: self.activeWebMount != nil,
            loadState: self.keeper.loadState,
            connectionStatus: self.connectionSyncModel.status,
            asksToPairAgain: self.tunnelManager.state.asksToPairAgain,
            isMomentary: self.isOnRightSide && !self.staysOutOfReach
        )
    }

    private var waitingForDashboardHandshake: Bool {
        InAppJournalPresentation.waitingForDashboardHandshake(
            hasWebMount: self.isShowingMountedWeb,
            overlay: self.mountedOverlay
        )
    }

    private var paneContent: some View {
        self.content
            .task(id: self.isOutOfReach) {
                self.staysOutOfReach = false
                guard self.isOutOfReach else { return }
                try? await Task.sleep(for: Self.outOfReachDelay)
                if !Task.isCancelled { self.staysOutOfReach = true }
            }
            .modifier(DashboardCover(admission: self.dashboard, waitingForWeb: self.waitingForDashboardHandshake, retryLoad: self.retry))
            // Explicit and independent of `ShellSurface`: the journal is the one native
            // pane that must stay opaque under the shared SunArc background, because the
            // `WKWebView` beneath it has no ground of its own to fall back on.
            .background(Color.deckGround.ignoresSafeArea())
            .navigationTitle(self.phoneJournalBarOwnedByHost ? "" : self.headingString)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar((self.hidesBar || self.phoneJournalBarOwnedByHost) ? .hidden : .automatic, for: .navigationBar)
            .overlay(alignment: .top) {
                // The pane keeps its standing heading for assistive tech when the bar
                // that draws it is hidden (unless the full-screen phone host owns the bar).
                if self.hidesBar, !self.phoneJournalBarOwnedByHost {
                    Color.clear
                        .frame(height: 1)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(self.journalIdentity.spokenValue)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("shell.pane.journal.heading")
                        .accessibilityFocused(self.$headingFocused)
                }
            }
            .toolbar {
                if !self.phoneJournalBarOwnedByHost {
                    if self.presentation.isPhoneModal {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(AppStrings.ios_home_done()) {
                                self.dismiss()
                            }
                        }
                    }
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 8) {
                            JournalMarkCompactChips(identity: self.journalIdentity)
                            JournalMarkInlineWords(words: self.journalIdentity.words)
                        }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(self.journalIdentity.spokenValue)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("shell.pane.journal.heading")
                            .accessibilityFocused(self.$headingFocused)
                    }
                }
            }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(self.phoneJournalBarOwnedByHost ? "" : "shell.pane.journal")
        .onChange(of: self.nav?.journalVisits) { _, _ in
            // At rest the journal leaves the focus alone until the owner goes to it.
            if self.rests, self.nav?.takeJournalFocus() == true { self.headingFocused = true }
        }
        .onAppear {
            if !self.phoneJournalBarOwnedByHost, (!self.rests || self.nav?.takeJournalFocus() == true) {
                self.headingFocused = true
            }
            self.appConfig.tilePins.setJournalVisible(true, id: self.journalVisibilityID)
            self.keeper.present(as: self.presenterID)
        }
        .onDisappear {
            self.keeper.leave(self.presenterID)
            self.appConfig.tilePins.setJournalVisible(false, id: self.journalVisibilityID)
            self.socialJoinGate.teardown()
        }
        .onChange(of: self.socialJoinOpenKey, initial: true) { _, key in
            guard !self.socialJoinGate.isOpen(for: key) else { return }
            self.socialJoinGate.beginOpen(
                key: key,
                path: self.path,
                socialJoinRequest: self.socialJoinRequest,
                state: self.socialJoinRequest == nil && self.keeper.hasCarriedPage ? nil : self.pendingSocialJoin,
                isPaired: self.appConfig.isPaired,
                journalSendConfirmed: self.appConfig.journalSendConfirmed,
                localPort: self.tunnelManager.activeConnection?.port,
                onResolvedWebNavigation: {
                    self.nav?.noteJournalNavigation()
                }
            )
        }
        .onChange(of: self.socialJoinProbeReadiness) { previous, current in
            self.socialJoinGate.connectionOrConfirmationChanged(
                previousPort: previous.localPort,
                isPaired: current.isPaired,
                journalSendConfirmed: current.journalSendConfirmed,
                localPort: current.localPort,
                state: self.pendingSocialJoin,
                onResolvedWebNavigation: {
                    self.nav?.noteJournalNavigation()
                }
            )
        }
        .onChange(of: self.socialJoinGate.phase) { _, phase in
            guard let request = self.socialJoinRequest, let path = phase.webPath,
                  self.socialJoinGate.activeOpenKey == self.socialJoinOpenKey else { return }
            self.onInviteSettled?(request, path)
        }
        .onChange(of: self.effectiveWebPath == nil) { _, gatingWeb in
            if gatingWeb {
                self.keeper.previousWebMount = nil
            }
        }
        .onChange(of: self.tunnelManager.activeConnection?.epoch) { _, epoch in
            if epoch != nil { self.keeper.connectionReturned() }
        }
        .onChange(of: self.dashboard.covered) { _, isCovered in
            if isCovered { self.keeper.forgetPlace() }
        }
        // Here too, because a pane opened from elsewhere in the app has a keeper of its own.
        .onChange(of: self.tunnelManager.state.asksToPairAgain) { _, isRefused in
            if isRefused { self.keeper.endPage(because: "refused") }
        }
        .onChange(of: self.keeper.pageGeneration) { _, _ in
            self.keeper.previousWebMount = self.activeWebMount
        }
        .onChange(of: self.activeWebMount, initial: true) { previousActive, mount in
            // The journal can briefly lose its tunnel while Safari is in front.
            // Keep the same document and session storage if that origin returns,
            // and retry automatically if the same origin came back after a failed load.
            switch InAppJournalPresentation.activeMountChangeAction(
                previousActive: previousActive,
                nextActive: mount,
                mounted: self.keeper.previousWebMount,
                loadState: self.keeper.loadState
            ) {
            case .keepCurrent:
                break
            case .mountNew:
                if mount.map({ self.keeper.hasReturned(for: $0.url) }) != true { self.keeper.loadState = .loading }
                self.keeper.previousWebMount = mount
            case .retryCurrent:
                self.keeper.loadState = .loading
                self.keeper.reloadToken += 1
            }
        }
        .onChange(of: self.appConfig.deviceID) { _, _ in self.dashboard.revoke() }
        .onChange(of: self.pairingOwnerID) { _, ownerID in
            self.dashboard.revoke()
            if self.keeper.previousWebMount?.ownerID != ownerID {
                self.keeper.previousWebMount = nil
            }
        }
        .onChange(of: self.appConfig.journalSendConfirmed) { _, confirmed in
            if !confirmed {
                self.dashboard.revoke()
                self.sharedReconnectLocation?.reset()
                self.reconnectLocation = JournalWebReconnectLocation()
                self.keeper.previousWebMount = nil
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !self.appConfig.isPaired {
            ScrollView {
                // The pane's title is already the mark, so the doors don't draw it again.
                JournalSetupRoute(showsMark: false, createIdentifier: "journal.createJournal") {
                    Button {
                        if self.presentation.isPhoneModal || self.dismissPhoneJournalHost != nil {
                            let spaceRef = self.activeExplicitJoinSpaceRef
                            let socialJoin = self.pendingSocialJoin
                            let router = self.pairFlowRouter
                            if let dismissHost = self.dismissPhoneJournalHost {
                                dismissHost()
                            } else {
                                self.dismiss()
                            }
                            Task { @MainActor in
                                router.present(.ceremony)
                                if let spaceRef {
                                    socialJoin?.requeueAfterAuth(spaceRef: spaceRef)
                                }
                            }
                        } else {
                            self.pairFlowRouter.present(.ceremony)
                        }
                    } label: {
                        JournalSetupPairLabel()
                    }
                    .accessibilityIdentifier("journal.alreadyHaveOne")
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !self.appConfig.journalSendConfirmed {
            switch InAppJournalPresentation.content(
                journalSendConfirmed: self.appConfig.journalSendConfirmed,
                resolvedURL: self.resolvedURL,
                awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
                status: self.connectionSyncModel.status,
                isStalled: self.connectionStallMonitor.isStalled
            ) {
            case .awaitingMarkConfirmation:
                VStack(spacing: 12) {
                    Text(SourceVocabulary.awaitingMarkConfirmationLine)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                    Text(SourceVocabulary.awaitingMarkConfirmationSubline)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button(SourceVocabulary.confirmTheMarkAction) {
                        self.confirmMarkTapped()
                    }
                    .buttonStyle(BrandProminentButtonStyle())
                    .accessibilityIdentifier("journal.awaitingMarkConfirmation.action")
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .web, .connectionLost:
                self.waitingView
            }
        } else {
            switch self.displayedSocialJoinPhase {
            case .waitingForConnection:
                self.waitingView
            case .probingInitial:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.deckGround)
                    .accessibilityIdentifier("journal.socialJoin.probing")
            case .initialProbeUnreachable where self.tunnelManager.state.asksToPairAgain,
                 .heldCard where self.tunnelManager.state.asksToPairAgain:
                self.refusedView
            case .initialProbeUnreachable:
                self.errorView(message: JournalWebPresentation.loadFailureMessage)
            case .heldCard(let kind, _, let isChecking, let notice):
                self.heldSocialJoinCard(kind: kind, isChecking: isChecking, notice: notice)
            case .loadWeb:
                if let mount = self.webMount {
                    let overlay = self.mountedOverlay
                    ZStack {
                        self.webView(for: mount)
                        .onChange(of: self.noticeSceneID, initial: true) { oldID, id in
                            if !id.isEmpty {
                                self.noticeCoverSceneID = id
                            }
                            Self.syncNoticeScene(
                                route: self.pendingRoute,
                                oldID: oldID,
                                newID: id,
                                covered: self.dashboard.covered
                            )
                        }
                        .onChange(of: self.dashboard.covered, initial: true) { _, covered in
                            Self.syncNoticeCover(
                                route: self.pendingRoute,
                                sceneID: self.noticeSceneID,
                                covered: covered
                            )
                        }
                        .onChange(of: self.path) { _, _ in
                            self.noticePageLeft = false
                        }
                        .onChange(of: self.openID) { _, _ in
                            self.noticePageLeft = false
                        }
                        .onDisappear {
                            let sceneID = self.noticeSceneID.isEmpty ? self.noticeCoverSceneID : self.noticeSceneID
                            self.pendingRoute?.reportCovered(id: sceneID, covered: false)
                        }
                        // A changed origin, paired journal, or owner needs a new document. Navigating
                        // between paths on the same journal reuses the existing WKWebView in place,
                        // and staying mounted through a same-port reconnect keeps the document alive.
                        .id(
                            "\(JournalWebView.webViewIdentity(for: mount.url, journalInstanceID: self.appConfig.deviceID))|"
                                + "\(mount.ownerID?.uuidString ?? "")|\(self.keeper.pageGeneration)"
                        )
                        .allowsHitTesting(!overlay.isOpaque && !self.keeper.isCovered)
                        .hiddenFromAssistiveTech(behindCover: overlay.isOpaque || self.keeper.isCovered)
                        if self.keeper.isCovered { self.checkingView(showsProgress: overlay == .none) }
                        self.overlayView(for: overlay)
                    }
                    // The page runs to the bottom of the window and is told the inset, so it keeps
                    // what can be tapped clear of it. Its covers go down as far as it does.
                    .ignoresSafeArea(.container, edges: (self.isOnRightSide || self.phoneJournalBarOwnedByHost) ? .bottom : [])
                    // Beside Home or in the full-screen phone journal, what lies around the page
                    // has the page's own ground, so the two meet without an edge. A cover brings its own.
                    .background {
                        if (self.isOnRightSide || self.phoneJournalBarOwnedByHost), !overlay.isOpaque, !self.keeper.isCovered {
                            SunArcGroundFill().ignoresSafeArea()
                        }
                    }
                } else {
                    self.waitingView
                }
            }
        }
    }

    private func webView(for mount: InAppJournalPresentation.WebMount) -> JournalWebView {
        JournalWebView(
            url: mount.url,
            reloadToken: self.keeper.reloadToken,
            navigationToken: self.nav?.journalNavigations ?? 0,
            journalInstanceID: self.appConfig.deviceID,
            pairingOwnerID: mount.ownerID,
            reconnectLocation: self.effectiveReconnectLocation,
            loadState: Bindable(self.keeper).loadState,
            diagnosticLog: self.diagnosticLog,
            admission: self.dashboard,
            isOverTile: self.isOverTile,
            importIntake: self.importIntake,
            exportTransferManager: self.journalExportTransferManager,
            exportLiveBaseURL: { [weak tunnelManager = self.tunnelManager] in
                guard let port = tunnelManager?.activeConnection?.port else { return nil }
                return URL(string: "http://127.0.0.1:\(port)")
            },
            exportTransportKind: { [weak tunnelManager = self.tunnelManager] in
                guard let tunnelManager else { return nil }
                switch tunnelManager.state {
                case .connected(_, let endpoint):
                    return endpoint == .remote ? "relay" : "local"
                default:
                    return nil
                }
            },
            noticeScript: NoticeRecovery.script(for: self.noticeHostState),
            noticeResignScript: NoticeRecovery.script(for: self.noticeResignState),
            onNoticeSelection: { selection in
                let covered = self.dashboard.covered || self.isBehindCover || self.scenePhase != .active
                return self.pendingRoute?.consume(
                    selection,
                    sceneID: self.noticeSceneID,
                    covered: covered
                ) ?? false
            },
            onNoticePageFailed: {
                _ = self.pendingRoute?.notePageFailed()
            },
            onNoticePageLoaded: {
                self.noticePageLeft = false
                self.pendingRoute?.notePageLoaded()
            },
            onNoticePageLeft: {
                self.noticePageLeft = true
            },
            expectedNoticePath: self.pendingRoute?.notice?.destinationPath,
            watchNoticeSelection: NoticeRecovery.watchesSelection(self.noticeHostState),
            tilesAvailable: self.appConfig.tilePins.tilesAvailable,
            needsTilesRecheck: self.appConfig.tilePins.needsTilesRecheck,
            tilesAvailableProvider: { [weak tilePins = self.appConfig.tilePins] in
                tilePins?.tilesAvailable ?? false
            },
            onTilesRouteVisit: { [weak tilePins = self.appConfig.tilePins] in
                tilePins?.check()
            },
            tileDismissCount: WebTileOpener.shared.dismissCount,
            canRefreshTilesOnDismiss: !self.dashboard.covered && self.tunnelManager.activeConnection != nil,
            isJournalReachable: self.tunnelManager.activeConnection != nil,
            wakeConnection: { [weak tunnelManager = self.tunnelManager] in
                tunnelManager?.wakeForPage() ?? false
            },
            keeper: self.keeper,
            isKeepable: self.activeExplicitJoinSpaceRef == nil,
            vacancies: self.keeper.vacancies
        )
    }

    private func preparing(_ preparation: JournalPreparation, size: CGSize) -> JournalPagePreparer {
        let currentLink = { @MainActor [appConfig = self.appConfig, tunnelManager = self.tunnelManager] () -> SharedSources.Connection? in
            guard let link = appConfig.tilePins.linkWhosePagesCanWait, let active = tunnelManager.activeConnection,
                  link.port == active.port, link.epoch == active.epoch else { return nil }
            return link
        }
        return JournalPagePreparer(
            preparation: preparation,
            link: currentLink(),
            currentLink: currentLink,
            path: self.tunnelManager.currentPathStatus,
            keeper: self.keeper,
            prepare: { link in
                guard let mount = self.activeWebMount, mount.ownerID == link.identity.owner, mount.url.port == link.port else { return }
                self.webView(for: mount).prepare(preparation, size: size, isCurrent: { currentLink() == link })
            }
        )
    }

    private func confirmMarkTapped() {
        let decision = AwaitingMarkConfirmationPrompt.decide(
            retrySettled: self.appConfig.retrySettleIfNeeded(),
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation
        )
        if decision.kickConfirmedSend {
            self.journalSendRelease?.kickConfirmedSend()
        }
        guard decision.present else { return }
        if self.presentation.isPhoneModal || self.dismissPhoneJournalHost != nil {
            let spaceRef = self.activeExplicitJoinSpaceRef
            let socialJoin = self.pendingSocialJoin
            let router = self.pairFlowRouter
            if let dismissHost = self.dismissPhoneJournalHost {
                dismissHost()
            } else {
                self.dismiss()
            }
            Task { @MainActor in
                router.present(.confirmHeldJournal)
                if let spaceRef {
                    socialJoin?.requeueAfterAuth(spaceRef: spaceRef)
                }
            }
        } else {
            self.pairFlowRouter.present(.confirmHeldJournal)
        }
    }

    /// The pair flow is the root's sheet, so the phone's journal leaves first. A held
    /// shared-space invite is not requeued: this device still counts as paired and confirmed, so
    /// cancelling would reopen the journal. The invite stays saved for the next ordinary open.
    private func pairAgainTapped() {
        if self.presentation.isPhoneModal || self.dismissPhoneJournalHost != nil {
            let router = self.pairFlowRouter
            if let dismissHost = self.dismissPhoneJournalHost {
                dismissHost()
            } else {
                self.dismiss()
            }
            Task { @MainActor in router.present(.ceremony) }
        } else {
            self.pairFlowRouter.present(.ceremony)
        }
    }

    private func heldSocialJoinCard(
        kind: SocialJoinCardKind,
        isChecking: Bool,
        notice: SocialJoinCardStatusNotice?
    ) -> some View {
        let title: String = switch kind {
        case .needsUpdate:
            AppStrings.ios_social_join_needsupdate_title()
        case .notReady:
            AppStrings.ios_social_join_notready_title()
        }
        let bodyText: String = switch kind {
        case .needsUpdate:
            AppStrings.ios_social_join_needsupdate_body()
        case .notReady:
            AppStrings.ios_social_join_notready_body()
        }
        let tryAgainLabel = isChecking
            ? AppStrings.ios_app_sourcestatecheckinglabel()
            : AppStrings.ios_lookup_migration_unsupported_action()
        let openJournalLabel = AppStrings.ios_social_join_openjournal()
        let discardLabel = AppStrings.ios_social_join_discard()
        let statusLine = notice.map(SocialJoinGateModel.statusText(for:))

        return GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("journal.socialJoin.title")

                    Text(bodyText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("journal.socialJoin.body")

                    if let statusLine {
                        Text(statusLine)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("journal.socialJoin.status")
                    }

                    VStack(spacing: 12) {
                        switch kind {
                        case .needsUpdate:
                            Button {
                                self.tryAgainHeldSocialJoin()
                            } label: {
                                Text(tryAgainLabel)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(BrandProminentButtonStyle())
                            .controlSize(.large)
                            .frame(minHeight: 44)
                            .disabled(isChecking)
                            .accessibilityIdentifier("journal.socialJoin.tryAgain")

                            Button {
                                self.openJournalKeepingHeldSocialJoin()
                            } label: {
                                Text(openJournalLabel)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(BrandQuietButtonStyle())
                            .controlSize(.large)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("journal.socialJoin.openJournal")

                        case .notReady:
                            Button {
                                self.openJournalKeepingHeldSocialJoin()
                            } label: {
                                Text(openJournalLabel)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(BrandProminentButtonStyle())
                            .controlSize(.large)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("journal.socialJoin.openJournal")

                            Button {
                                self.tryAgainHeldSocialJoin()
                            } label: {
                                Text(tryAgainLabel)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(BrandQuietButtonStyle())
                            .controlSize(.large)
                            .frame(minHeight: 44)
                            .disabled(isChecking)
                            .accessibilityIdentifier("journal.socialJoin.tryAgain")
                        }

                        Button {
                            self.discardHeldSocialJoin()
                        } label: {
                            Text(discardLabel)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("journal.socialJoin.discard")
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: 420)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.deckGround)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(
            kind == .needsUpdate ? "journal.socialJoin.needsUpdate" : "journal.socialJoin.notReady"
        )
    }

    private func tryAgainHeldSocialJoin() {
        self.socialJoinGate.tryAgainFromCard(
            localPort: self.tunnelManager.activeConnection?.port,
            state: self.pendingSocialJoin,
            onRetryTunnel: { Task { await self.tunnelManager.retryNow() } },
            onResolvedWebNavigation: { self.nav?.noteJournalNavigation() }
        )
    }

    private func openJournalKeepingHeldSocialJoin() {
        self.socialJoinGate.openJournalFromCard {
            self.nav?.noteJournalNavigation()
        }
    }

    private func discardHeldSocialJoin() {
        self.socialJoinGate.discardInviteFromCard(state: self.pendingSocialJoin) {
            self.nav?.noteJournalNavigation()
        }
    }

    @ViewBuilder
    private var waitingView: some View {
        if self.tunnelManager.state.asksToPairAgain {
            self.refusedView
        } else {
            self.connectionWaitingView
        }
    }

    /// Over a page that is back on screen and still checking its own lock. That normally takes no
    /// time to speak of, so nothing moves unless it does.
    @ViewBuilder
    private func checkingView(showsProgress: Bool) -> some View {
        if case .stalled = self.keeper.reveal {
            self.stalledView
        } else {
            SlowProgressView(isAllowed: showsProgress)
        }
    }

    private var stalledView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(ConnectionSyncStatus.connecting.statusLine)
                .font(.subheadline)
                .foregroundStyle(Color.inkSoft)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("shell.pane.journal.waiting")
            Button(AppStrings.ios_migration_offline_action(), action: self.retryStalledPage)
                .buttonStyle(BrandProminentButtonStyle())
                .accessibilityHint(AppStrings.ios_portal_attemptstoreconnecttoyourjournal())
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.deckGround)
    }

    private func retryStalledPage() {
        // With no connection the page can't check anything. It is asked again when one returns.
        if self.tunnelManager.activeConnection == nil {
            Task { await self.tunnelManager.retryNow() }
        } else if !self.keeper.askAgain() {
            self.retry()
        }
    }

    /// The journal answered and refused this device. Trying again can't help; pairing can.
    private var refusedView: some View {
        VStack(spacing: 12) {
            Text(SourceVocabulary.rePairLine)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
            Text(SourceVocabulary.rePairSubline)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(SourceVocabulary.stallPairAgainLabel) {
                self.pairAgainTapped()
            }
            .buttonStyle(BrandProminentButtonStyle())
            .accessibilityIdentifier("journal.pairAgain")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.deckGround)
    }

    /// No live tunnel yet: show the connection as it is rather than an error, and let
    /// the journal load on its own once the tunnel is back.
    private var connectionWaitingView: some View {
        // Only states that hold on this pane: a bare "offline" would read as the
        // phone being offline, and "connected" can't sit over a journal that isn't
        // showing yet.
        let (line, attemptInFlight): (String, Bool) = switch self.connectionSyncModel.status {
        case .connecting, .connectedIdle, .connectedWaiting, .connectedTransferring:
            (ConnectionSyncStatus.connecting.statusLine, true)
        case .reconnecting:
            (ConnectionSyncStatus.reconnecting.statusLine, true)
        case .offline, .unreachable:
            (ConnectionSyncStatus.unreachable.statusLine, false)
        }
        return VStack(spacing: 12) {
            if attemptInFlight {
                ProgressView()
            }
            Text(line)
                .font(attemptInFlight ? .subheadline : .headline)
                .foregroundStyle(attemptInFlight ? Color.inkSoft : .primary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("shell.pane.journal.waiting")

            if !attemptInFlight {
                Button(AppStrings.ios_migration_offline_action(), action: self.retry)
                    .buttonStyle(BrandProminentButtonStyle())
                    .accessibilityHint(AppStrings.ios_portal_attemptstoreconnecttoyourjournal())
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.deckGround)
    }

    @ViewBuilder
    private func overlayView(for overlay: InAppJournalPresentation.MountedOverlay) -> some View {
        switch overlay {
        case .none:
            EmptyView()
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.deckGround.opacity(0.75))
        case .waiting:
            self.waitingView
        case .error(let message):
            self.errorView(message: message)
        }
    }

    private func errorView(message: String) -> some View {
        VStack(spacing: 12) {
            Text(message)
                .font(.headline)
                .multilineTextAlignment(.center)

            Button(AppStrings.ios_migration_offline_action(), action: self.retry)
                .buttonStyle(BrandProminentButtonStyle())
                .accessibilityHint(AppStrings.ios_portal_attemptstoreconnecttoyourjournal())
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.deckGround)
    }

    private func retry() {
        switch self.socialJoinGate.phase {
        case .initialProbeUnreachable:
            self.socialJoinGate.retryInitialUnreachable(
                localPort: self.tunnelManager.activeConnection?.port,
                state: self.pendingSocialJoin,
                onRetryTunnel: { Task { await self.tunnelManager.retryNow() } },
                onResolvedWebNavigation: { self.nav?.noteJournalNavigation() }
            )
            return
        case .waitingForConnection:
            if let port = self.tunnelManager.activeConnection?.port {
                self.socialJoinGate.connectionOrConfirmationChanged(
                    previousPort: nil,
                    isPaired: self.appConfig.isPaired,
                    journalSendConfirmed: self.appConfig.journalSendConfirmed,
                    localPort: port,
                    state: self.pendingSocialJoin,
                    onResolvedWebNavigation: { self.nav?.noteJournalNavigation() }
                )
            } else {
                Task { await self.tunnelManager.retryNow() }
            }
            return
        case .loadWeb, .probingInitial, .heldCard:
            break
        }
        guard self.resolvedURL != nil else {
            if self.webMount == nil { self.keeper.loadState = JournalWebPresentation.connectionLostState }
            Task { await self.tunnelManager.retryNow() }
            return
        }
        self.keeper.reloadToken += 1
    }

    @MainActor
    static func syncNoticeScene(
        route: PendingNotificationRouteState?,
        oldID: String,
        newID: String,
        covered: Bool
    ) {
        if !oldID.isEmpty, oldID != newID {
            route?.reportCovered(id: oldID, covered: false)
        }
        if !newID.isEmpty {
            route?.reportCovered(id: newID, covered: covered)
        }
    }

    @MainActor
    static func syncNoticeCover(
        route: PendingNotificationRouteState?,
        sceneID: String,
        covered: Bool
    ) {
        route?.reportCovered(id: sceneID, covered: covered)
    }

}

/// An opaque cover that shows progress only once the wait is long enough to notice.
private struct SlowProgressView: View {
    let isAllowed: Bool
    @State private var isSlow = false

    var body: some View {
        ZStack {
            Color.deckGround
            if self.isSlow, self.isAllowed { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { self.isSlow = true }
        }
    }
}
