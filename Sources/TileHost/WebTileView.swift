// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// Where one open tile's web view is, and whether it is still being made.
@MainActor
final class WebTileMount {
    let panes = PagePanes()
    var isMounting = false
}

/// Tells when the owner types in the tile, scrolls it with a trackpad, or presses something in it with
/// an assistive technology. The app sees none of these as a touch in the tile. This listens in a world
/// the tile's own page can't reach, and hears that there was some input, never what.
///
/// Swiped words, suggestions and dictation come without a key press, so text counts as well. The page
/// can bring about events that look just as real, with `execCommand` or a click on a label. Its own
/// code is then still running underneath, and nothing is when the owner did it.
@MainActor
final class WebTileInputWatch: NSObject, WKScriptMessageHandler {
    static let shared = WebTileInputWatch { WebTileOpener.shared.noteActivity(inScene: $0) }
    static let world = WKContentWorld.world(name: "solstone-tile-input")
    static let handlerName = "tileInput"
    static let script = """
    (() => {
      const port = window.webkit.messageHandlers.\(handlerName);
      let last = -Infinity;
      const note = event => {
        const now = performance.now();
        if (!event.isTrusted || now - last < 500 || new Error().stack.includes('\\n')) return;
        last = now;
        port.postMessage(null);
      };
      for (const kind of ['keydown', 'beforeinput', 'wheel', 'click']) {
        window.addEventListener(kind, note, { capture: true, passive: true });
      }
    })();
    """
    /// With the scene the page is in.
    private let onInput: (String?) -> Void

    init(onInput: @escaping (String?) -> Void) { self.onInput = onInput }

    func install(in controller: WKUserContentController) {
        controller.add(self, contentWorld: Self.world, name: Self.handlerName)
        controller.addUserScript(WKUserScript(
            source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.world
        ))
    }

    /// Everything done in this page counts as input, touches too.
    func watch(_ webView: WKWebView) {
        install(in: webView.configuration.userContentController)
        webView.addGestureRecognizer(TouchDownWatcher { [weak self, weak webView] _ in self?.onInput(webView?.sceneID) })
    }

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) { self.onInput(message.webView?.sceneID) }
}

/// The tile's locked web view. It is made once for each opening, and goes along when the window
/// changes shape and the tile is shown in another place.
private struct WebTileSurface: UIViewRepresentable {
    let session: WebTileSession
    let mount: WebTileMount

    func makeUIView(context: Context) -> UIView {
        let container = mount.panes.makePane()
        container.backgroundColor = .clear
        container.addGestureRecognizer(TouchDownWatcher { _ in WebTileOpener.shared.noteActivity() })
        guard let host = session.host else { return container }
        if let view = host.webView {
            mount.panes.show(view)
        } else if !mount.isMounting {
            mount.isMounting = true
            let mount = self.mount
            let session = self.session
            Task { @MainActor [weak session] in
                do {
                    let view = try await host.open(frame: CGRect(origin: .zero, size: mount.panes.size))
                    WebTileInputWatch.shared.install(in: view.configuration.userContentController)
                    mount.isMounting = false
                    guard let session, session.isOpen else { return }
                    mount.panes.show(view)
                } catch {
                    session?.close(.ended)
                }
            }
        }
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        uiView.accessibilityElementsHidden = context.environment.isBehindCover
    }
}

/// The tile, or one line in its place, behind the tile's own unlock cover.
struct WebTileBody: View {
    private let opener = WebTileOpener.shared

    var body: some View {
        ZStack {
            Color.deckGround.ignoresSafeArea()
            if let session = opener.session {
                WebTileSurface(session: session, mount: opener.mount)
                    .id(ObjectIdentifier(session))
                    .ignoresSafeArea(edges: .bottom)
            } else if let notice = opener.notice {
                Text(notice)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(24)
            }
        }
        .modifier(DashboardCover(admission: opener.admission, waitingForWeb: false, retryLoad: {}))
        .modifier(WebTileLockWatch())
    }
}

/// What closes an open tile when its lock is due. The tile has it while it is on screen, and the
/// shell while the tile waits out of sight for room to come back.
struct WebTileLockWatch: ViewModifier {
    var isOn = true
    @Environment(AppConfig.self) private var appConfig
    @Environment(\.scenePhase) private var scenePhase
    private let opener = WebTileOpener.shared

    private struct Watched: Equatable {
        let session: ObjectIdentifier?
        let isOn: Bool
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: appConfig.tilePins.dashboardLockRevision) { _, _ in if isOn { opener.statusChanged() } }
            .onChange(of: appConfig.tilePins.availability) { _, _ in if isOn { opener.statusChanged() } }
            .onChange(of: scenePhase) { _, phase in if isOn { opener.scenePhaseChanged(phase) } }
            .task(id: Watched(session: opener.session.map(ObjectIdentifier.init), isOn: isOn)) {
                if isOn { await opener.watchIdle() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                if isOn { opener.deviceLocked() }
            }
    }
}

/// The bar's `more options` menu, the same on every form factor.
private struct WebTileMoreMenu: View {
    @Environment(AppConfig.self) private var appConfig
    private let opener = WebTileOpener.shared

    private var isPinned: Bool {
        guard let tileId = opener.tileId else { return false }
        return appConfig.tilePins.pins.contains { $0.tileID == tileId }
    }

    var body: some View {
        Menu {
            Button(AppStrings.ios_webtile_menu_reload()) { opener.reload() }
            Button(AppStrings.ios_webtile_menu_manage()) { opener.manage() }
            if self.isPinned {
                Button(AppStrings.ios_home_tile_menu_unpin()) { opener.unpin() }
            }
        } label: {
            Label(AppStrings.ios_webtile_bar_more(), systemImage: "ellipsis.circle")
        }
        .accessibilityIdentifier("webTile.more")
    }
}

/// The tile on the right, beside Home or in its place, under a native bar the tile can't reach.
struct WebTilePane: View {
    @Environment(ShellNavModel.self) private var nav
    private let opener = WebTileOpener.shared

    var body: some View {
        WebTileBody()
            .navigationTitle(opener.title)
            .navigationSubtitle(opener.origin ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { opener.reload() } label: {
                        Label(AppStrings.ios_webtile_bar_reload(), systemImage: "arrow.clockwise")
                    }
                    .accessibilityIdentifier("webTile.reload")
                    Button { nav.toggleHomeBesideTile() } label: {
                        if nav.homeHidden {
                            Label(AppStrings.ios_webtile_bar_exitfullscreen(), systemImage: "arrow.down.right.and.arrow.up.left")
                        } else {
                            Label(AppStrings.ios_webtile_bar_fullscreen(), systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    .accessibilityIdentifier("webTile.fullScreen")
                    WebTileMoreMenu()
                }
            }
    }
}

/// The iPhone's full-screen tile: a native top bar with `back` and `more options`. A record
/// the tile opens comes up over it; closing that returns to the tile.
struct WebTilePhoneView: View {
    private let opener = WebTileOpener.shared

    var body: some View {
        @Bindable var opener = self.opener
        NavigationStack {
            WebTileBody()
                .navigationTitle(opener.title)
                .navigationSubtitle(opener.origin ?? "")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { opener.ownerClosed() } label: {
                            Label(AppStrings.ios_webtile_bar_back(), systemImage: "chevron.backward")
                        }
                        .accessibilityIdentifier("webTile.back")
                    }
                    ToolbarItem(placement: .topBarTrailing) { WebTileMoreMenu() }
                }
        }
        .sheet(item: $opener.record) { record in
            InAppJournalView(mark: RootShellView.storedJournalMark(), presentation: .phoneModal, path: record.journalPath, openID: UUID(), isOverTile: true)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }
}

/// Presents the tile as a full-screen cover from whichever presentation is on top when it
/// opens: the shell itself, or a journal sheet over it.
struct WebTileCoverHost: ViewModifier {
    var enabled = true
    @Environment(ShellNavModel.self) private var nav: ShellNavModel?
    @State private var anchor = UUID()
    private let opener = WebTileOpener.shared

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: Binding(
                get: { opener.isShowing && opener.coverAnchor == anchor },
                set: { presented in if !presented, opener.coverAnchor == anchor { opener.ownerClosed() } }
            ), onDismiss: {
                if opener.presentedCover == anchor { opener.presentedCover = nil }
            }) {
                WebTilePhoneView()
                    .onAppear { opener.presentedCover = anchor }
            }
            .onAppear { if enabled { opener.addCoverAnchor(anchor, in: nav) } }
            .onDisappear { opener.removeCoverAnchor(anchor) }
    }
}
