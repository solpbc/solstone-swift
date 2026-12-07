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

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button {
            Task {
                await WebTileOpener.shared.open(tileId: self.pin.tileID, manifestCid: self.pin.manifestCID, title: self.pin.title)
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
                    Text(self.pin.title)
                        .font(ShellFont.tileName)
                        .foregroundStyle(self.offline ? AnyShapeStyle(Color.inkSoft) : AnyShapeStyle(.primary))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(self.subline)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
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

/// The letter chip's colors: the package's own when they reach 4.5:1, else neutral.
nonisolated enum TileLetterChipColors: Equatable {
    case package(ground: UIColor, ink: UIColor)
    case neutral

    static let minimumContrast = 4.5

    static func resolve(background: String?, ink: String?) -> TileLetterChipColors {
        guard let ground = background.flatMap(Self.rgb), let text = ink.flatMap(Self.rgb),
              Self.contrast(ground, text) >= Self.minimumContrast
        else { return .neutral }
        return .package(
            ground: UIColor(red: ground.0, green: ground.1, blue: ground.2, alpha: 1),
            ink: UIColor(red: text.0, green: text.1, blue: text.2, alpha: 1)
        )
    }

    /// `#RGB` or `#RRGGBB`, nothing else.
    static func rgb(_ hex: String) -> (Double, Double, Double)? {
        guard hex.hasPrefix("#") else { return nil }
        var digits = String(hex.dropFirst())
        guard digits.count == 3 || digits.count == 6, digits.allSatisfy(\.isHexDigit) else { return nil }
        if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard let value = UInt32(digits, radix: 16) else { return nil }
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    /// WCAG 2 contrast ratio.
    static func contrast(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
        func channel(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func luminance(_ c: (Double, Double, Double)) -> Double {
            0.2126 * channel(c.0) + 0.7152 * channel(c.1) + 0.0722 * channel(c.2)
        }
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func == (lhs: TileLetterChipColors, rhs: TileLetterChipColors) -> Bool {
        switch (lhs, rhs) {
        case (.neutral, .neutral): true
        case (.package(let a, let b), .package(let c, let d)): a == c && b == d
        default: false
        }
    }
}

/// Arranging, on every movable card: drag (long press, then drag), `move earlier` and
/// `move later` in the long-press menu and as accessibility actions, and `remove from
/// home` on a tile card.
struct HomeCardArranging: ViewModifier {
    let key: HomeCardKey
    let canMoveEarlier: Bool
    let canMoveLater: Bool
    let isDropTarget: Bool
    let onMove: (Int) -> Void
    let onDrop: (HomeCardKey) -> Void
    let onTargeted: (Bool) -> Void
    let onUnpin: (() -> Void)?

    func body(content: Content) -> some View {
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
    }
}

#if DEBUG
/// Synthetic tiles for UI tests and screenshots. Made up: no journal ever held them.
enum TilePinsDebugFixtures {
    static let iconCID = "bafkreigh2akiscaildcqabsyg3dfr6chu3fgpregiymsck7e7aqa4s52zy"

    static var pins: [TilePin] {
        [
            TilePin(
                tileID: "tl_0a1b2c3d4e5f60718293a4b5",
                manifestCID: "bafyreiei43iqqdbyvllk4uwt72k3lippamhgodlnlxuyapttkouvx4umq4",
                name: "who i talked with this month",
                icons: [TilePinIcon(src: "icon.png", cid: Self.iconCID, contentType: "image/png", sizes: "128x128", purpose: nil)],
                origin: .agent(label: "Claude"),
                pinnedAtMs: 1_765_000_000_000
            ),
            TilePin(
                tileID: "tl_1b2c3d4e5f60718293a4b5c6",
                manifestCID: "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku",
                name: "gib the cat",
                themeColor: "#F2C14E",
                backgroundColor: "#1F3A5F",
                origin: .ownerFile,
                pinnedAtMs: 1_765_000_100_000
            ),
            TilePin(
                tileID: "tl_2c3d4e5f60718293a4b5c6d7",
                manifestCID: "bafyreibvjvcv745gig4mvqs4hctx4zfkono4rjejm2ta6gtyzkqxfjeily",
                name: "minesweeper",
                themeColor: "#CCCCCC",
                backgroundColor: "#DDDDDD",
                origin: .atprotoRecord(handleHint: "alice.example.com"),
                pinnedAtMs: 1_765_000_200_000
            ),
        ]
    }

    /// A drawn PNG, so the icon path runs through the real decoder.
    static var icons: [String: Data] {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128), format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }())
        let data = renderer.pngData { context in
            UIColor(red: 0.97, green: 0.55, blue: 0.20, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
            UIColor(red: 1, green: 0.93, blue: 0.82, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 18, y: 30, width: 52, height: 52))
            UIColor(red: 0.45, green: 0.22, blue: 0.08, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 58, y: 50, width: 52, height: 52))
        }
        return [Self.iconCID: data]
    }
}
#endif
