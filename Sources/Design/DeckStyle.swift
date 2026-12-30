// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreText
import SwiftUI
import UIKit
import os

/// The Day Home background's light day ground is the deck's tile cream (sun-arc §6 lets a
/// surface use another F3 ground there). The light night and true dark, and the whole dark
/// row, are the pattern's own; which row shows is the owner's light or dark setting.
nonisolated enum DeckSunArcPalette {
    static let value = SunArcGroundPalette(lightDayHex: "#FCF3E4")
}

/// The shell's usage tokens: the ground it sits on, the surfaces that sit on the
/// ground, and the measurements both are laid out from.
///
/// Identity values (sol orange, gold, cream) are CMO's and live in `Colors.swift`,
/// mirrored by `make brand-sync`. Everything here is *usage* — how those values are
/// applied on a product surface — which is VPX's to set. Nothing below introduces a
/// new brand colour; the dark grounds are the warm neutrals sol cream implies, so a
/// surface reads as the same product in either appearance.
///
/// Why this exists: the shell had been drawing itself on `systemGroupedBackground`,
/// which is a neutral grey in both appearances. That is a competent iOS app and it is
/// nobody's product. The deck is the one surface an owner sees every day.
extension Color {
    /// The ground the deck sits on. Warm cream by day, a warm near-black by night —
    /// both carry the same hue family as sol orange, so the app never goes grey.
    static let deckGround = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.071, green: 0.063, blue: 0.051, alpha: 1)   // #121010
            : UIColor(red: 0.988, green: 0.953, blue: 0.894, alpha: 1)   // sol cream
    })

    /// A tile, a grouped row, a card: the surface that sits *on* the ground.
    static let deckSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.125, green: 0.114, blue: 0.098, alpha: 1)   // #201D19
            : UIColor(red: 0.996, green: 0.988, blue: 0.973, alpha: 1)   // sol cream bright
    })

    /// A surface raised one step above `deckSurface` — the row inside a card, the
    /// selected state. Kept distinct so nesting never has to reuse the same fill.
    static let deckSurfaceRaised = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.169, green: 0.153, blue: 0.129, alpha: 1)   // #2B2721
            : UIColor(red: 1.000, green: 1.000, blue: 1.000, alpha: 1)
    })

    /// The hairline that separates a surface from the ground. Carries a little warmth
    /// so the edge does not read as a grey system separator.
    static let deckHairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.000, green: 0.882, blue: 0.729, alpha: 0.10)
            : UIColor(red: 0.427, green: 0.318, blue: 0.169, alpha: 0.14)
    })

    /// The line the journal's page draws beside its menu, for the edge between Home and what is on
    /// the right. The same values as the page's own, so the two lines match.
    static let journalHairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.282, green: 0.251, blue: 0.220, alpha: 1)   // #484038
            : UIColor(red: 0.925, green: 0.890, blue: 0.816, alpha: 1)   // #ECE3D0
    })

    /// Orange that stays legible as a *tint* in both appearances. On the dark ground
    /// the brand orange is bright enough to use directly; on cream it needs the ink
    /// value to clear contrast. `textOrangeAA` is normal-size text on light ground.
    static let solOrangeAdaptive = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.949, green: 0.643, blue: 0.318, alpha: 1)
            : UIColor(red: 0.690, green: 0.416, blue: 0.102, alpha: 1)   // orange ink
    })

    /// Orange text on a card, such as a row that is a link. In light the brand orange is 2.4:1
    /// there and the orange ink 4.2:1, both too pale for text this size; this is 4.9:1.
    static let cardLink = Color(uiColor: UIColor { traits in
        UIColor(traits.userInterfaceStyle == .dark ? Color.solOrange : Color.textOrangeAA)
    })

    /// Text on a sol-orange fill, in both appearances: ink, 7.08:1. White on that orange is 2.5:1.
    static let inkOnBrand = Color(red: 0.102, green: 0.102, blue: 0.102)   // #1A1A1A

    /// Secondary text that still reads as text: a sub-line, the line under an action.
    /// The system's `.secondary` measured about 4:1 on the deck's surfaces.
    static let inkSoft = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.816, green: 0.776, blue: 0.722, alpha: 1)   // #D0C6B8
            : UIColor(red: 0.357, green: 0.322, blue: 0.275, alpha: 1)   // #5B5246
    })

    /// Unselected platform icon badge in the computer chooser: subtle warm parchment by day,
    /// warm charcoal by night.
    static let platformBadgeSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.204, green: 0.176, blue: 0.149, alpha: 1)   // #342D26
            : UIColor(red: 0.961, green: 0.922, blue: 0.863, alpha: 1)   // #F5EBDC
    })

    /// Unselected monochrome platform icon stroke/fill inside `platformBadgeSurface`.
    static let platformBadgeInk = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.910, green: 0.867, blue: 0.816, alpha: 1)   // #E8DDD0
            : UIColor(red: 0.290, green: 0.239, blue: 0.192, alpha: 1)   // #4A3D31
    })

    /// High-contrast red for attention icons, dots, labels, and verdict lines.
    /// Clears WCAG AA on both `deckSurface` (5.30:1 light / 8.84:1 dark) and
    /// `attentionSurface` (4.92:1 light / 8.60:1 dark).
    static let attentionInk = Color("SendState/NeedsAttention/Foreground")

    /// Subtle warm red-tinted card surface for items that need attention.
    /// Primary ink clears 19.0:1 light / 16.3:1 dark; `inkSoft` clears 6.93:1 / 9.67:1.
    static let attentionSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.180, green: 0.106, blue: 0.098, alpha: 1)   // #2E1B19
            : UIColor(red: 0.992, green: 0.945, blue: 0.937, alpha: 1)   // #FDF1EF
    })

    /// Crisp red border stroke for attention tiles and cards.
    static let attentionBorder = Color("SendState/NeedsAttention/Dot").opacity(0.55)
}

/// The app's filled button: ink on sol orange, 7.08:1 in either appearance. The system's
/// prominent style puts white on this orange, 2.5:1. It sizes to its label like the system
/// button, so a row, banner or snackbar that holds one still fits. Disabled, it drops the
/// orange so it can't be mistaken for the next step.
struct BrandProminentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let large = self.controlSize == .large || self.controlSize == .extraLarge
        configuration.label
            .foregroundStyle(self.isEnabled ? Color.inkOnBrand : Color.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, large ? 20 : 14)
            .padding(.vertical, large ? 14 : 8)
            .background(Capsule().fill(self.isEnabled
                ? Color.solOrange.opacity(configuration.isPressed ? 0.8 : 1)
                : Color.secondary.opacity(0.15)))
            .contentShape(Capsule())
    }
}

/// The app's quieter button: ink on the raised surface, with an edge you can see. The system's
/// outline style puts orange-brown on a peach fill, 3.1:1. It sizes to its label like the
/// system button. A destructive one keeps its red.
struct BrandQuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let large = self.controlSize == .large || self.controlSize == .extraLarge
        let ink: Color = configuration.role == .destructive ? .red : .primary
        configuration.label
            .foregroundStyle(self.isEnabled ? ink : Color.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, large ? 20 : 14)
            .padding(.vertical, large ? 14 : 8)
            .background(Capsule().fill(Color.deckSurfaceRaised.opacity(configuration.isPressed ? 0.6 : 1)))
            .overlay(Capsule().stroke(Color.primary.opacity(self.isEnabled ? 0.22 : 0.12), lineWidth: 1))
            .contentShape(Capsule())
    }
}

/// Switches between prominent and quiet capsule styling without changing button view identity.
struct BrandAdaptiveButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let large = self.controlSize == .large || self.controlSize == .extraLarge
        let fill: Color = if self.prominent {
            self.isEnabled
                ? Color.solOrange.opacity(configuration.isPressed ? 0.8 : 1)
                : Color.secondary.opacity(0.15)
        } else {
            Color.deckSurfaceRaised.opacity(configuration.isPressed ? 0.6 : 1)
        }
        let ink: Color = if !self.isEnabled {
            Color.secondary
        } else if self.prominent {
            Color.inkOnBrand
        } else {
            configuration.role == .destructive ? .red : .primary
        }
        configuration.label
            .foregroundStyle(ink)
            .multilineTextAlignment(.center)
            .padding(.horizontal, large ? 20 : 14)
            .padding(.vertical, large ? 14 : 8)
            .background(Capsule().fill(fill))
            .overlay {
                if !self.prominent {
                    Capsule().stroke(Color.primary.opacity(self.isEnabled ? 0.22 : 0.12), lineWidth: 1)
                }
            }
            .contentShape(Capsule())
    }
}

/// Measurements the shell is laid out from. One place, so a margin cannot drift
/// between the deck, a pane and a detail view.
nonisolated enum ShellMetrics {
    /// The gutter every surface uses against the screen edge.
    static let screenMargin: CGFloat = 16
    /// Between two tiles, and between two cards.
    static let gutter: CGFloat = 12
    /// Inside a card.
    static let surfacePadding: CGFloat = 16
    /// Inside a deck tile. Tighter than a card's: the deck's job is to show every
    /// source at once, and at 16 the seven-tile deck overflowed the screen by about
    /// half a row — which reads as broken rather than as scrollable.
    static let tilePadding: CGFloat = 12
    /// A tile's top line: the glyph, and the switch where there is one. Reserved on every
    /// tile so names line up across a row.
    static let tileTopLineHeight: CGFloat = 44
    /// The container radius the deck sits within.
    static let containerRadius: CGFloat = 28

    /// A tile's corner.
    ///
    /// ⚠ Deliberately a uniform radius rather than `ConcentricRectangle`, and this is
    /// a correction to the shell contract rather than a shortcut. Concentric corners
    /// are defined *relative to the container and the view's inset from it*: they are
    /// right for one view sitting inside a rounded container, and wrong for a grid,
    /// because every tile more than `containerRadius` away from the container's corner
    /// resolves to a radius of zero. That is precisely what shipped — the deck drew
    /// `ConcentricRectangle` with no container shape at all and every tile came out
    /// hard-cornered. A grid of peers needs one radius, applied uniformly.
    static let tileRadius: CGFloat = 22
    static var tileShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: self.tileRadius, style: .continuous)
    }

    /// A grouped card inside a pane or a detail view. Slightly tighter than a tile so
    /// nesting a card inside a pane never reads as two tiles.
    static let cardRadius: CGFloat = 18
    static var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: self.cardRadius, style: .continuous)
    }
    /// Vertical rhythm between a section's heading and its content.
    static let sectionSpacing: CGFloat = 8
    /// Between two sections.
    static let sectionGap: CGFloat = 24
    /// The widest a page on top of the journal gets, whatever is on it, so a row's end stays
    /// near its name.
    static let paneColumn: CGFloat = 680
}

/// Puts a destination on the shell's accent and shared SunArc scene.
///
/// Applied once at the shell's destination container rather than per-view, so a pane
/// cannot be added later and quietly arrive on `systemGroupedBackground` with a
/// system-green switch — which is exactly how the five shelf panes had drifted from
/// the deck they open from.
///
/// The scene is drawn inside each native navigation content host, where it cannot be
/// covered by that host's opaque system background. `SunArcContentBackground` reads
/// the root host's shared moment and global viewport, so every host shows its piece of
/// one sun. Cards and tiles retain their explicit fills above it. The journal remains
/// deliberately opaque, and beside Home a page on top of it sits on the plain ground:
/// there the sun belongs to Home and to the journal.
///
/// `scrollContentBackground(.hidden)` is what lets a `List` show the ground through;
/// without it the List paints its own grouped grey over everything below.
struct ShellSurface: ViewModifier {
    var tint: Color = .solOrange

    @Environment(\.isOnRightSide) private var isOnRightSide

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background {
                if self.isOnRightSide {
                    Color.deckGround.ignoresSafeArea()
                } else {
                    SunArcContentBackground().ignoresSafeArea()
                }
            }
            .tint(self.tint)
    }
}

/// The column of a page that scrolls as one: centered under the title. Its caller adds the margin.
private struct PaneColumn: ViewModifier {
    @Environment(\.isOnRightSide) private var isOnRightSide
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        content.frame(maxWidth: self.width, alignment: .leading)
    }

    private var width: CGFloat {
        if self.isOnRightSide { return ShellMetrics.paneColumn }
        return self.horizontalSizeClass == .regular ? 560 : .infinity
    }
}

/// A bar title drawn by hand, so it can take focus, in the face the bar gives every other title.
/// Only beside Home, where pages with both kinds follow each other in one place.
private struct PaneBarTitle: ViewModifier {
    @Environment(\.isOnRightSide) private var isOnRightSide

    func body(content: Content) -> some View {
        if self.isOnRightSide {
            content.font(ShellFont.display(17, relativeTo: .headline))
        } else {
            content
        }
    }
}

/// A page that is a list: its rows are the app's own cards, in the shared column.
///
/// SwiftUI takes a card's color from each row and has no setting for a whole list, so a page
/// that uses a plain `List` gets the system's grey, cooler in dark than every other card. A row
/// or section that sets its own background keeps it. Orange text gets the shade that can be read
/// on a card; switches keep the brand orange.
struct PaneList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        List { self.content.listRowBackground(Color.deckSurface) }
            .modifier(PaneListColumn())
            .tint(.cardLink)
            .toggleStyle(PaneSwitch())
    }
}

/// The same for a page of controls.
struct PaneForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Form { self.content.listRowBackground(Color.deckSurface) }
            .modifier(PaneListColumn())
            .tint(.cardLink)
            .toggleStyle(PaneSwitch())
    }
}

private struct PaneSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(.solOrange)
    }
}

/// An icon in the bar on top of a page. The sky shines through the bar's glass, and orange or red
/// gets lost there, so it has the full label color like the arrow back; its shape says what it does.
struct PaneBarIcon: View {
    let systemName: String

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Image(systemName: self.systemName)
            .foregroundStyle(Color(uiColor: self.isEnabled ? .label : .tertiaryLabel))
    }
}

/// A group with a title. The title stands straight on the sky, where the system's grey gets lost
/// on the sun's ring and tips, so it has the full label color.
extension Section where Parent == Text, Content: View, Footer == EmptyView {
    init(paneTitle: String, @ViewBuilder content: () -> Content) {
        self.init(content: content) {
            Text(paneTitle).foregroundStyle(Color(uiColor: .label))
        }
    }
}

/// The same column for a page that is a list. Only beside Home: elsewhere a list keeps the
/// system's own margins.
private struct PaneListColumn: ViewModifier {
    private nonisolated struct Room: Equatable, Sendable {
        var width: CGFloat = 0
        /// What the system keeps for itself at each side, such as the clock's strip on an open
        /// iPhone Duo. A list's own margins include it, and margins it is given don't.
        var leading: CGFloat = 0
        var trailing: CGFloat = 0
    }

    @Environment(\.isOnRightSide) private var isOnRightSide
    @State private var room = Room()

    func body(content: Content) -> some View {
        content
            .contentMargins(.leading, self.margin.map { $0 + self.room.leading }, for: .scrollContent)
            .contentMargins(.trailing, self.margin.map { $0 + self.room.trailing }, for: .scrollContent)
            .onGeometryChange(for: Room.self) {
                Room(width: $0.size.width, leading: $0.safeAreaInsets.leading, trailing: $0.safeAreaInsets.trailing)
            } action: { self.room = $0 }
    }

    private var margin: CGFloat? {
        guard self.isOnRightSide else { return nil }
        return max(ShellMetrics.screenMargin, (self.room.width - ShellMetrics.paneColumn) / 2)
    }
}

extension View {
    /// A page with orange text of its own on cards passes `cardLink`.
    func shellSurface(tint: Color = .solOrange) -> some View {
        self.modifier(ShellSurface(tint: tint))
    }

    func paneColumn() -> some View { self.modifier(PaneColumn()) }

    func paneBarTitle() -> some View { self.modifier(PaneBarTitle()) }
}

/// The shelf drawer's measurements.
///
/// Taken from a working reference (Bluesky on iPhone, screen
/// recording sampled frame by frame 2026-09-01), because the shelf is one of the few
/// surfaces where a widely-used app has already answered the question and an owner
/// arrives with the expectation already formed.
///
/// Measured there: panel **320 pt of a 402 pt screen** (~80%), the shell **translated
/// right by exactly the panel width** rather than being covered, a black scrim at
/// **~0.41** over the displaced shell, a row pitch of ~54 pt, and the whole motion
/// settling in roughly **0.3 s**. No close button anywhere — the dimmed shell is the
/// way back, which is the part every owner already knows.
nonisolated enum ShelfMetrics {
    /// The scrim leaves the shell clearly legible while making it plainly inactive.
    static let scrimOpacity: Double = 0.4
    static let openDuration: Double = 0.3
    /// A row: glyph, label, and room to hit.
    static let rowHeight: CGFloat = 54
    /// The gutter the panel's content sits in.
    static let panelPadding: CGFloat = 20
    /// How much shell stays visible beside the panel. It has to be worth tapping and
    /// worth reading — a sliver reads as a rendering artefact rather than as "your
    /// day is still there". ⚠ A UI test independently requires at least 24 pt.
    static let minimumShellSliver: CGFloat = 72

    static func panelWidth(containerWidth: CGFloat) -> CGFloat {
        max(240, min(320, containerWidth - self.minimumShellSliver))
    }
}

/// The brand display face, and where it is allowed.
///
/// Comfortaa is bundled and was already being used for a few block titles, but the
/// surfaces an owner actually looks at — the greeting, the tile names, the pane
/// titles — were all system text. A display/text pairing is what makes a shell read
/// as a product rather than a settings app: Comfortaa carries the *names* of things,
/// SF carries everything the owner has to read closely (state, sub-lines, values,
/// long copy), where its legibility and its Dynamic Type behaviour are worth more.
nonisolated enum ShellFont {
    /// The large navigation title: the greeting, a pane's name.
    static func display(_ size: CGFloat, relativeTo style: Font.TextStyle) -> Font {
        .custom("Comfortaa-Bold", size: size, relativeTo: style)
    }

    /// A tile's or a row's name.
    static var tileName: Font { self.display(17, relativeTo: .headline) }
    /// A section heading inside a pane or a detail view.
    static var sectionTitle: Font { self.display(18, relativeTo: .headline) }

    private struct LeadingCacheKey: Hashable, Sendable {
        let text: String
        let sizeBitPattern: UInt
        let styleRawValue: String
        let dynamicTypeSize: DynamicTypeSize
    }

    private static let comfortaaCharacterSet: CharacterSet? = {
        guard let font = UIFont(name: "Comfortaa-Bold", size: 17) else { return nil }
        return CTFontCopyCharacterSet(font as CTFont) as CharacterSet
    }()

    /// Vietnamese letters, most with two marks. Comfortaa has them, but stacks them taller than its
    /// own lines allow for.
    private static let stackedLetters: ClosedRange<Unicode.Scalar> = "\u{1EA0}"..."\u{1EF9}"

    private static func fitsItsLines(_ text: String, drawn: CharacterSet) -> Bool {
        text.unicodeScalars.allSatisfy { drawn.contains($0) && !Self.stackedLetters.contains($0) }
    }

    static let leadingCacheCapacity = 256
    private static let leadingCache = BoundedLRUCache<LeadingCacheKey, CGFloat>(
        capacity: ShellFont.leadingCacheCapacity
    )
    private static let leadingComputeCount = OSAllocatedUnfairLock<Int>(initialState: 0)

    static var leadingComputeCountForTesting: Int {
        Self.leadingComputeCount.withLock { $0 }
    }

    static var leadingCacheCountForTesting: Int {
        Self.leadingCache.count
    }

    static func resetLeadingCacheForTesting() {
        Self.leadingCache.removeAll()
        Self.leadingComputeCount.withLock { $0 = 0 }
    }

    static func computeLeadingUncached(
        of text: String, size: CGFloat, relativeTo style: Font.TextStyle, dynamicTypeSize: DynamicTypeSize
    ) -> CGFloat {
        guard size.isFinite, size > 0, let font = UIFont(name: "Comfortaa-Bold", size: size) else { return 0 }
        let drawn = CTFontCopyCharacterSet(font as CTFont) as CharacterSet
        guard !Self.fitsItsLines(text, drawn: drawn) else { return 0 }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let scaled = UIFontMetrics(forTextStyle: style.uiKit).scaledFont(for: font, compatibleWith: traits)
        return HomeTileFit.leading(of: text, font: scaled)
    }

    /// The room lines of `text` need beyond what the brand face asks for. None where Comfortaa
    /// has every letter and room for it: those lines stay as the face sets them.
    static func leading(
        of text: String, size: CGFloat, relativeTo style: Font.TextStyle, dynamicTypeSize: DynamicTypeSize
    ) -> CGFloat {
        guard size.isFinite, size > 0 else { return 0 }
        guard let drawn = Self.comfortaaCharacterSet else { return 0 }
        guard !Self.fitsItsLines(text, drawn: drawn) else { return 0 }
        let key = LeadingCacheKey(
            text: text,
            sizeBitPattern: size.bitPattern,
            styleRawValue: style.uiKit.rawValue,
            dynamicTypeSize: dynamicTypeSize
        )
        if let cached = Self.leadingCache.value(for: key) {
            return cached
        }
        Self.leadingComputeCount.withLock { $0 += 1 }
        guard let font = UIFont(name: "Comfortaa-Bold", size: size) else { return 0 }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let scaled = UIFontMetrics(forTextStyle: style.uiKit).scaledFont(for: font, compatibleWith: traits)
        let computed = HomeTileFit.leading(of: text, font: scaled)
        Self.leadingCache.insert(computed, for: key)
        return computed
    }

    /// Capped, the way Apple's own large titles are: a navigation title is a
    /// single truncating line, so letting it grow the full accessibility range
    /// turns `good evening` into `good eveni…` and loses the word. Everything
    /// below it still scales without a ceiling.
    static func navigationLargeTitle(compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        let large = UIFont(name: "Comfortaa-Bold", size: 32) ?? .systemFont(ofSize: 32, weight: .bold)
        return UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: large, maximumPointSize: 40, compatibleWith: traits)
    }

    /// Put the brand face on every navigation bar title.
    ///
    /// SwiftUI has no modifier for the large-title font, so this is the appearance
    /// proxy — called once at launch. Both the large and inline titles are set, so a
    /// pane that collapses its title mid-scroll does not change typeface on the way.
    /// ⚠ Scaled through `UIFontMetrics`, so Dynamic Type still moves it.
    @MainActor
    static func applyNavigationBarAppearance() {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()

        appearance.largeTitleTextAttributes = [.font: self.navigationLargeTitle()]
        if let inline = UIFont(name: "Comfortaa-Bold", size: 17) {
            appearance.titleTextAttributes = [
                .font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: inline),
            ]
        }

        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
    }
}

private nonisolated extension Font.TextStyle {
    var uiKit: UIFont.TextStyle {
        switch self {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .headline: .headline
        default: preconditionFailure("ShellTitle isn't used at this text style")
        }
    }
}

/// A name or heading in the brand face that can take more than one line.
///
/// Comfortaa has no letters for most scripts, so another font draws those, and the lines are still
/// set only as far apart as Comfortaa asks. In Marathi and Hindi the signs above one line then touch
/// the line before it. This gives each text the room its own letters need.
struct ShellTitle: View {
    private let text: String
    private let size: CGFloat
    private let style: Font.TextStyle
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// A tile's or a row's name, unless told otherwise.
    init(_ text: String, size: CGFloat = 17, relativeTo style: Font.TextStyle = .headline) {
        self.text = text
        self.size = size
        self.style = style
    }

    var body: some View {
        Text(verbatim: self.text)
            .font(ShellFont.display(self.size, relativeTo: self.style))
            .lineSpacing(ShellFont.leading(
                of: self.text, size: self.size, relativeTo: self.style, dynamicTypeSize: self.dynamicTypeSize
            ))
    }
}

/// The glyph that stands for a source, everywhere it appears.
///
/// The shell had no source iconography at all: every tile was a word and a switch,
/// which is what made the deck read as a settings list rather than a set of things
/// the owner owns. One glyph per kind, resolved here so the tile, the add-more row
/// and the status breakdown cannot drift apart.
nonisolated extension SourceKind {
    var glyph: String {
        switch self {
        case .observer: "waveform"
        case .location: "mappin.and.ellipse"
        case .screencast: "display"
        case .watch: "applewatch"
        case .calendar: "calendar"
        case .safari: "safari"
        case .obsidian: "doc.text"
        case .screenshots: "camera.viewfinder"
        case .photos: "photo.on.rectangle.angled"
        case .folders: "folder"
        }
    }
}
