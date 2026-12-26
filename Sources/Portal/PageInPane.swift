// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import UIKit

/// A web page that moves from one pane to another without being loaded again.
extension UIView {
    /// The scene it is on screen in, if it is in one.
    var sceneID: String? { self.window?.windowScene?.session.persistentIdentifier }

    /// Fills the pane. One that is only being made has no size yet, and the page keeps the one it
    /// had until then, or it would be drawn as a sliver on its way there.
    func fill(pane: UIView) {
        guard !pane.bounds.isEmpty else { return self.autoresizingMask = [] }
        self.frame = pane.bounds
        self.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    /// It still has the size it had in its last pane.
    var isWaitingForPane: Bool { self.autoresizingMask.isEmpty }

    /// For the pane to call when it is laid out, in case the page is still waiting for its size.
    func fillIfWaiting(pane: UIView) {
        if self.isWaitingForPane { self.fill(pane: pane) }
    }
}

/// The panes one page could be shown in. While a window changes shape there can be more than one,
/// and some are made and never come on screen. The page is in the one that came on screen last.
@MainActor
final class PagePanes {
    final class Pane: UIView {
        fileprivate weak var panes: PagePanes?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            self.panes?.windowChanged(of: self)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if let page = self.panes?.page, page.superview === self { page.fillIfWaiting(pane: self) }
        }
    }

    private struct Entry { weak var pane: Pane? }
    private var entries: [Entry] = []
    private(set) weak var page: UIView?

    var size: CGSize { self.best?.bounds.size ?? .zero }
    /// The window one of them is in. None is while the page waits or something is pushed over it.
    var window: UIWindow? { self.best?.window }

    func makePane() -> Pane {
        let pane = Pane()
        pane.panes = self
        self.entries.removeAll { $0.pane == nil }
        self.entries.append(Entry(pane: pane))
        self.settle()
        return pane
    }

    func show(_ page: UIView) {
        self.page = page
        self.settle()
    }

    private func windowChanged(of pane: Pane) {
        if pane.window != nil {
            self.entries.removeAll { $0.pane == nil || $0.pane === pane }
            self.entries.append(Entry(pane: pane))
        }
        self.settle()
    }

    private var best: Pane? {
        let panes = self.entries.compactMap(\.pane)
        return panes.last { $0.window != nil } ?? panes.first { $0 === self.page?.superview } ?? panes.last
    }

    private func settle() {
        guard let page = self.page, let pane = self.best, page.superview !== pane else { return }
        page.fill(pane: pane)
        pane.addSubview(page)
    }
}
