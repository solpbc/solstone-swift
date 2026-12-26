// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

/// A pinned tile on home: its glyph, its title, where it came from, and `↗`.
///
/// It shares the source tile's surface and rhythm, so the grid reads as one set. The
/// `↗` sits where a source has its switch, so a tile never looks like something to
/// turn on. It never shows a preview, a number or anything from the journal.
struct HomePinnedTileCard: View {
    let pin: TilePin
    let iconData: Data?
    /// The journal can't be reached: the card stays, goes quieter, and says so.
    let offline: Bool

    @Environment(ShellNavModel.self) private var nav: ShellNavModel?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.narrowTileWidth) private var narrowTileWidth

    var body: some View {
        Button {
            Task {
                await WebTileOpener.shared.open(
                    tileId: self.pin.tileID, manifestCid: self.pin.manifestCID, title: self.pin.title, in: self.nav
                )
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    TileGlyphChip(pin: self.pin, iconData: self.iconData, quiet: self.offline)
                    Spacer(minLength: 4)
                    Image(systemName: "arrow.up.right")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .opacity(self.offline ? 0.45 : 1)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: ShellMetrics.tileTopLineHeight, alignment: .top)
                VStack(alignment: .leading, spacing: 4) {
                    HomeTileText(self.pin.title, role: .name)
                        .foregroundStyle(self.offline ? AnyShapeStyle(Color.inkSoft) : AnyShapeStyle(.primary))
                        .tileLineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    HomeTileText(self.subline, role: .line)
                        .foregroundStyle(.secondary)
                        .tileLineLimit(self.offline ? 2 : 1)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: self.offline || self.narrowTileWidth != nil)
                }
                .accessibilityHidden(true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(ShellMetrics.tilePadding)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(ShellMetrics.tileShape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Self.spokenLabel(for: self.pin, offline: self.offline))
        .accessibilityHint(self.offline ? "" : AppStrings.ios_home_tile_a11y_hint())
        .accessibilityIdentifier("dayHome.tile.tile.\(self.pin.tileID)")
        .background(Color.deckSurface, in: ShellMetrics.tileShape)
        .overlay {
            ShellMetrics.tileShape.stroke(Color.deckHairline, lineWidth: 0.5)
        }
        .hoverEffect(.highlight)
    }

    private var subline: String {
        self.offline ? AppStrings.ios_home_tile_offline() : Self.originLine(self.pin.origin)
    }

    static func originLine(_ origin: TilePinOrigin) -> String {
        switch origin {
        case .agent(let label):
            AppStrings.ios_home_tile_origin_agent(label)
        case .ownerFile:
            AppStrings.ios_home_tile_origin_file()
        case .atprotoRecord(let handle?) where !handle.isEmpty:
            AppStrings.ios_home_tile_origin_record(handle)
        case .atprotoRecord:
            AppStrings.ios_home_tile_origin_record_nohandle()
        }
    }

    /// `who i talked with this month, tile, made by Claude`. The spoken label carries the
    /// whole origin even where the card truncates it.
    static func spokenLabel(for pin: TilePin, offline: Bool) -> String {
        AppStrings.joinedComma([
            pin.title,
            AppStrings.ios_home_tile_a11y_kind(),
            offline ? AppStrings.ios_home_tile_offline() : self.originLine(pin.origin),
        ])
    }
}

/// The card's glyph: the package's own raster icon, or its first letter on its colors.
struct TileGlyphChip: View {
    let pin: TilePin
    let iconData: Data?
    let quiet: Bool

    @ScaledMetric(relativeTo: .headline) private var side: CGFloat = 34

    var body: some View {
        self.content
            .frame(width: self.side, height: self.side)
            .clipShape(RoundedRectangle(cornerRadius: self.side * 0.26, style: .continuous))
            .saturation(self.quiet ? 0 : 1)
            .opacity(self.quiet ? 0.55 : 1)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var content: some View {
        if let iconData, let image = UIImage(data: iconData) {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
        } else {
            let colors = TileLetterChipColors.resolve(background: self.pin.backgroundColor, ink: self.pin.themeColor)
            ZStack {
                switch colors {
                case .package(let ground, let ink):
                    Rectangle().fill(Color(uiColor: ground))
                    self.letter.foregroundStyle(Color(uiColor: ink))
                case .neutral:
                    Rectangle().fill(Color.deckSurfaceRaised)
                    RoundedRectangle(cornerRadius: self.side * 0.26, style: .continuous)
                        .strokeBorder(Color.deckHairline, lineWidth: 1)
                    self.letter.foregroundStyle(.primary)
                }
            }
        }
    }

    private var letter: some View {
        Text(self.pin.title.first.map(String.init) ?? "")
            .font(ShellFont.display(17, relativeTo: .headline))
    }
}

/// Arranging, on every movable card: drag (long press, then drag), `move earlier` and
/// `move later` in the long-press menu and as accessibility actions, and `remove from
/// home` on a tile card.
struct HomeCardArranging: ViewModifier {
    let enabled: Bool
    let key: HomeCardKey
    let canMoveEarlier: Bool
    let canMoveLater: Bool
    let isDropTarget: Bool
    let onMove: (Int) -> Void
    let onDrop: (HomeCardKey) -> Void
    let onTargeted: (Bool) -> Void
    let onUnpin: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if self.enabled {
            content
                .overlay {
                    if self.isDropTarget {
                        ShellMetrics.tileShape.stroke(Color.solOrange, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                            .accessibilityHidden(true)
                    }
                }
                .contextMenu {
                    Button {
                        self.onMove(-1)
                    } label: {
                        Label(AppStrings.ios_home_tile_menu_earlier(), systemImage: "arrow.up")
                    }
                    .disabled(!self.canMoveEarlier)
                    Button {
                        self.onMove(1)
                    } label: {
                        Label(AppStrings.ios_home_tile_menu_later(), systemImage: "arrow.down")
                    }
                    .disabled(!self.canMoveLater)
                    if let onUnpin {
                        Button(action: onUnpin) {
                            Label(AppStrings.ios_home_tile_menu_unpin(), systemImage: "pin.slash")
                        }
                    }
                }
                .accessibilityActions {
                    if self.canMoveEarlier {
                        Button(AppStrings.ios_home_tile_menu_earlier()) { self.onMove(-1) }
                    }
                    if self.canMoveLater {
                        Button(AppStrings.ios_home_tile_menu_later()) { self.onMove(1) }
                    }
                    if let onUnpin {
                        Button(AppStrings.ios_home_tile_menu_unpin(), action: onUnpin)
                    }
                }
                .draggable(self.key.rawValue)
                .dropDestination(for: String.self) { items, _ in
                    guard let raw = items.first, let dragged = HomeCardKey(rawValue: raw), dragged != self.key else { return false }
                    self.onDrop(dragged)
                    return true
                } isTargeted: { targeted in
                    self.onTargeted(targeted)
                }
        } else {
            content
        }
    }
}
