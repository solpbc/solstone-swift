// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

/// The whole window, and the crease through it if the device folds.
nonisolated struct ShellWindow: Equatable, Sendable {
    /// All of the window, with the parts the system's bars and the keyboard take.
    var size: CGSize = .zero
    /// The crease, whether the device is flat or half open. Nil on a device that doesn't fold.
    var crease: CGRect?
    /// What the system keeps clear at each side edge.
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    /// What the window's own buttons take of the top bar, in a window on iPad.
    var leadingCorner: CGFloat = 0

    init(size: CGSize = .zero, crease: CGRect? = nil) {
        self.size = size
        self.crease = crease
    }

    init(_ proxy: GeometryProxy) {
        let insets = proxy.safeAreaInsets
        self.size = CGSize(
            width: proxy.size.width + insets.leading + insets.trailing,
            height: proxy.size.height + insets.top + insets.bottom
        )
        self.leadingInset = insets.leading
        self.trailingInset = insets.trailing
        self.leadingCorner = proxy.containerCornerInsets.topLeading.width
        if #available(iOS 27.1, *) {
            self.crease = proxy.reservedRegions(kind: .division, options: .includeInactive).first?.frame
                .offsetBy(dx: insets.leading, dy: insets.top)
        }
    }

    /// The window's size before anything in it has been laid out, so the first frame already has
    /// the right shape. Unknown while there is more than one window to choose from.
    @MainActor
    static func beforeLayout() -> ShellWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard scenes.count == 1, let scene = scenes.first else { return ShellWindow() }
        return ShellWindow(size: scene.effectiveGeometry.coordinateSpace.bounds.size)
    }
}

/// How Home and the journal share a window that has room for both: Home on the left, the journal
/// on the right.
nonisolated struct ShellSides: Equatable, Sendable {
    static let minimumWindow = CGSize(width: 660, height: 480)
    static let homeMinimum: CGFloat = 320
    static let homeMaximum: CGFloat = 404
    /// What Home leaves the journal before Home itself grows past its minimum.
    static let journalRoom: CGFloat = 436
    /// The least the journal gets when Home needs more room for the owner's text size.
    static let journalMinimum: CGFloat = 340

    let home: CGFloat
    /// The crease of a half-open device, which holds nothing to read or tap.
    let gap: CGFloat
    let right: CGFloat

    /// Nil where only one side fits.
    static func plan(window: ShellWindow, dynamicTypeSize: DynamicTypeSize) -> ShellSides? {
        let size = window.size
        guard size.width >= self.minimumWindow.width, size.height >= self.minimumWindow.height else { return nil }
        let homeForTiles = deckWidth(forTwoTilesAt: dynamicTypeSize)
        let sides: ShellSides
        if let crease = window.crease, crease.height > crease.width, crease.minX > 0, crease.maxX < size.width {
            sides = ShellSides(home: crease.minX, gap: crease.width, right: size.width - crease.maxX)
        } else {
            let home = min(
                max(size.width - self.journalRoom, self.homeMinimum, min(homeForTiles, size.width - self.journalMinimum)),
                self.homeMaximum
            )
            sides = ShellSides(home: home, gap: 0, right: size.width - home)
        }
        return !dynamicTypeSize.isAccessibilitySize && sides.home >= homeForTiles ? sides : nil
    }

    /// In the background the last shape stays, so the pictures the system takes in other sizes tear
    /// nothing down.
    static func settled(
        from last: ShellSides?, window: ShellWindow, dynamicTypeSize: DynamicTypeSize, scenePhase: ScenePhase
    ) -> ShellSides? {
        guard scenePhase != .background, window != ShellWindow() else { return last }
        return self.plan(window: window, dynamicTypeSize: dynamicTypeSize)
    }
}

/// The side of the window the owner used last. With room for only one, that is the one that stays.
nonisolated enum ShellSide: Equatable, Sendable {
    case home
    case right
}

/// How the right side is shown when it has the window to itself.
nonisolated enum OneSideAlone: Equatable, Sendable {
    /// Nothing of it can be shown now, so Home has the window.
    case home
    case journal
    case status
    /// In Home's own stack, with a way back to Home.
    case page

    /// The journal and status come up as they do on a phone, over Home. Two presentations can't
    /// come up at once, so with another already up (`isBusy`) there is only Home behind it.
    static func right(
        journalRested: Bool, hasTop: Bool, root: ShellDestination, hasPushedPages: Bool, isBusy: Bool
    ) -> OneSideAlone {
        if journalRested, !hasTop { return isBusy ? .home : .journal }
        if root == .status, !hasPushedPages, !isBusy { return .status }
        return .page
    }
}
