// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The tile's locked web view, mounted once per opening.
private struct WebTileSurface: UIViewRepresentable {
    let session: WebTileSession

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        container.addGestureRecognizer(WebTileTouchWatcher { WebTileOpener.shared.noteActivity() })
        guard let host = session.host else { return container }
        let session = self.session
        Task { @MainActor [weak container, weak session] in
            do {
                let view = try await host.open(frame: container?.bounds ?? .zero)
                guard let container, let session, session.isOpen else { return }
                view.frame = container.bounds
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                container.addSubview(view)
            } catch {
                session?.close(.ended)
            }
        }
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        uiView.accessibilityElementsHidden = context.environment.isBehindCover
    }
}

/// Notes every touch that starts in the tile without taking part in it: it never recognizes,
/// so the tile's own handling is untouched.
private final class WebTileTouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let touched: () -> Void

    init(_ touched: @escaping () -> Void) {
        self.touched = touched
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        touched()
        state = .failed
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// The tile, or one line in its place, behind the tile's own unlock cover.
struct WebTileBody: View {
    @Environment(AppConfig.self) private var appConfig
    @Environment(\.scenePhase) private var scenePhase
    private let opener = WebTileOpener.shared

    var body: some View {
        ZStack {
            Color.deckGround.ignoresSafeArea()
            if let session = opener.session {
                WebTileSurface(session: session)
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
        .onChange(of: appConfig.tilePins.dashboardLockRevision) { _, _ in opener.statusChanged() }
        .onChange(of: appConfig.tilePins.availability) { _, _ in opener.statusChanged() }
        .onChange(of: scenePhase) { _, phase in opener.scenePhaseChanged(phase) }
        .task(id: opener.session.map(ObjectIdentifier.init)) { await opener.watchIdle() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            opener.deviceLocked()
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

/// The iPad detail column: the tile under a native bar the tile can't reach.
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
                    Button { nav.toggleDeckVisibility() } label: {
                        if nav.columnVisibility == .detailOnly {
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
            InAppJournalView(mark: RootShellView.storedJournalMark(), presentation: .phoneModal, path: record.journalPath, openID: UUID())
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
    }
}

/// Presents the tile as a full-screen cover from whichever presentation is on top when it
/// opens: the shell itself, or a journal sheet over it.
struct WebTileCoverHost: ViewModifier {
    var enabled = true
    @State private var anchor = UUID()
    private let opener = WebTileOpener.shared

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: Binding(
                get: { opener.isShowing && opener.coverAnchor == anchor },
                set: { presented in if !presented, opener.coverAnchor == anchor { opener.ownerClosed() } }
            )) {
                WebTilePhoneView()
            }
            .onAppear { if enabled { opener.coverAnchors.append(anchor) } }
            .onDisappear { opener.coverAnchors.removeAll { $0 == anchor } }
    }
}
