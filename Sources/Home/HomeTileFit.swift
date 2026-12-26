// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreText
import SwiftUI
import UIKit

private struct NarrowTileWidthKey: EnvironmentKey { static let defaultValue: CGFloat? = nil }

extension EnvironmentValues {
    /// How wide one tile is when Home has the journal beside it. Nil when Home has the window to
    /// itself, where a tile has the room it was drawn for.
    var narrowTileWidth: CGFloat? {
        get { self[NarrowTileWidthKey.self] }
        set { self[NarrowTileWidthKey.self] = newValue }
    }
}

/// Fits a tile's words to a narrow tile, in this order: wrap between words at full size, draw a
/// word that is still too wide smaller, then break it where its language hyphenates. A word is
/// never broken anywhere else.
///
/// The system wraps between spaces. Where a line has to end anywhere else it is set here: the
/// system breaks Burmese inside a syllable, and hyphenates a word as late as it can.
nonisolated enum HomeTileFit {
    struct Fit: Equatable {
        /// The words, with a line break wherever the system would choose a worse one.
        let text: String
        let size: CGFloat
        /// What a script drawn in a taller font than the one asked for needs between its lines.
        var leading: CGFloat = 0
    }

    /// As much as stays together on one line.
    struct Piece: Equatable {
        let whole: String
        /// It is the first half of a broken word.
        var endsLine = false

        var trimmed: String { HomeTileFit.trimmed(self.whole) }
        var endsInSpace: Bool { self.whole.last?.isWhitespace == true }
    }

    /// Each size is measured on its own, because a system font spaces its letters by size.
    static func fit(
        _ text: String, size: CGFloat, smallest: CGFloat, available: CGFloat, locale: Locale,
        font: (CGFloat) -> UIFont
    ) -> Fit {
        var fit = self.fitted(text, size: size, smallest: smallest, available: available, locale: locale, font: font)
        fit.leading = self.leading(of: text, font: font(fit.size))
        return fit
    }

    /// Lines are set as far apart as `font` asks for, even where another font draws the letters.
    /// Burmese and Telugu stack theirs above and below the line, so they would touch.
    static func leading(of text: String, font: UIFont) -> CGFloat {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard !ink.isNull, !ink.isEmpty else { return 0 }
        return max(0, (ink.height + font.pointSize * 0.08 - font.lineHeight).rounded(.down))
    }

    /// The lines `text` takes with no word broken. Nil when a word is too wide for a line.
    static func lines(of text: String, font: UIFont, available: CGFloat, locale: Locale) -> [String]? {
        let pieces = self.pieces(of: text, locale: locale)
        guard pieces.allSatisfy({ self.width(of: $0.trimmed, font: font) <= available }) else { return nil }
        return self.lines(of: pieces, font: font, available: available)
    }

    /// The least height that shows all of the letters in `lines` when they are centered in it. Some
    /// scripts reach well above and below the line.
    static func inkHeight(of lines: [String], font: UIFont) -> CGFloat {
        let middle = CGFloat(lines.count) * font.lineHeight / 2
        let reach = lines.enumerated().map { index, text -> CGFloat in
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            guard !ink.isNull, !ink.isEmpty else { return 0 }
            let baseline = CGFloat(index) * font.lineHeight + font.ascender
            return max(middle - (baseline - ink.maxY), baseline - ink.minY - middle)
        }
        return 2 * (reach.max() ?? 0)
    }

    private static func fitted(
        _ text: String, size: CGFloat, smallest: CGFloat, available: CGFloat, locale: Locale,
        font: (CGFloat) -> UIFont
    ) -> Fit {
        guard available > 0, size > 0 else { return Fit(text: text, size: size) }
        var pieces = self.pieces(of: text, locale: locale)
        func widest(at size: CGFloat) -> CGFloat {
            let drawn = font(size)
            return pieces.map { self.width(of: $0.trimmed, font: drawn) }.max() ?? 0
        }
        let step = size / 68
        var fitted = size
        while widest(at: fitted) > available, fitted - step >= smallest { fitted -= step }
        if widest(at: fitted) > available {
            let drawn = font(fitted)
            pieces = pieces.flatMap { piece in
                guard self.width(of: piece.trimmed, font: drawn) > available else { return [piece] }
                return self.halves(of: piece, font: drawn, available: available, locale: locale) ?? [piece]
            }
            // Nowhere to break it, so the size gives way instead of the word.
            while widest(at: fitted) > available, fitted > 2 * step { fitted -= step }
        }

        let drawn = font(fitted)
        let isBroken = pieces.contains { $0.endsLine }
        guard isBroken || (pieces.dropLast().contains { !$0.endsInSpace } && self.width(of: text, font: drawn) > available)
        else { return Fit(text: text, size: fitted) }
        return Fit(text: self.lines(of: pieces, font: drawn, available: available).joined(separator: "\n"), size: fitted)
    }

    /// `text` cut everywhere a line may end. Languages written without spaces are cut between
    /// their words too.
    static func pieces(of text: String, locale: Locale) -> [Piece] {
        let words = self.ranges(of: text, unit: kCFStringTokenizerUnitWord, locale: locale)
        var pieces: [Piece] = []
        var start = 0
        for range in self.ranges(of: text, unit: kCFStringTokenizerUnitLineBreak, locale: locale) {
            // In Thai the two disagree about compounds, and a compound stays whole.
            let end = range.upperBound
            if words.contains(where: { $0.lowerBound < end && end < $0.upperBound }) { continue }
            pieces.append(Piece(whole: (text as NSString).substring(with: NSRange(start ..< end))))
            start = end
        }
        return pieces
    }

    private static func ranges(of text: String, unit: CFOptionFlags, locale: Locale) -> [Range<Int>] {
        let source = text as CFString
        let whole = CFRange(location: 0, length: CFStringGetLength(source))
        guard whole.length > 0,
              let tokenizer = CFStringTokenizerCreate(nil, source, whole, unit, locale as CFLocale)
        else { return [] }
        var ranges: [Range<Int>] = []
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            ranges.append(range.location ..< range.location + range.length)
        }
        return ranges
    }

    /// As few lines as will do, each about as long as the others.
    private static func lines(of pieces: [Piece], font: UIFont, available: CGFloat) -> [String] {
        func filled(_ limit: CGFloat) -> (lines: [String], widest: CGFloat) {
            var lines: [String] = []
            var line = ""
            for (index, piece) in pieces.enumerated() {
                let longer = line + piece.whole
                if !line.isEmpty,
                   pieces[index - 1].endsLine || self.width(of: self.trimmed(longer), font: font) > limit {
                    lines.append(self.trimmed(line))
                    line = piece.whole
                } else {
                    line = longer
                }
            }
            lines.append(self.trimmed(line))
            return (lines, lines.map { self.width(of: $0, font: font) }.max() ?? 0)
        }
        var best = filled(available)
        while true {
            let tighter = filled(best.widest - 1)
            guard tighter.lines.count == best.lines.count, tighter.widest < best.widest else { return best.lines }
            best = tighter
        }
    }

    /// A word in two, at the place that leaves its halves most even. In a German compound that is
    /// nearly always the seam between its words.
    private static func halves(of piece: Piece, font: UIFont, available: CGFloat, locale: Locale) -> [Piece]? {
        let word = piece.whole as NSString
        let best = self.hyphenationPoints(in: piece.trimmed, locale: locale)
            .map { point -> (halves: [Piece], wider: CGFloat) in
                let halves = [
                    Piece(whole: word.substring(to: point) + "-", endsLine: true),
                    Piece(whole: word.substring(from: point)),
                ]
                return (halves, halves.map { self.width(of: $0.trimmed, font: font) }.max() ?? 0)
            }
            .min { $0.wider < $1.wider }
        guard let best, best.wider <= available else { return nil }
        return best.halves
    }

    static func hyphenationPoints(in word: String, locale: Locale) -> [Int] {
        let language = locale as CFLocale
        guard CFStringIsHyphenationAvailableForLocale(language) else { return [] }
        let source = word as CFString
        let whole = CFRange(location: 0, length: CFStringGetLength(source))
        var points: [Int] = []
        var limit = whole.length
        while limit > 0 {
            let point = CFStringGetHyphenationLocationBeforeIndex(source, limit, whole, 0, language, nil)
            guard point != kCFNotFound, point > 0, point < limit else { break }
            points.append(point)
            limit = point
        }
        return points
    }

    private static func trimmed(_ text: String) -> String {
        var text = text
        while text.last?.isWhitespace == true { text.removeLast() }
        return text
    }

    static func width(of text: String, font: UIFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}

/// The words on a tile. On a wide tile they are drawn as they always were.
struct HomeTileText: View {
    enum Role {
        case name
        case state
        case line
    }

    let text: String
    let role: Role
    @Environment(\.narrowTileWidth) private var narrowTileWidth
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight

    init(_ text: String, role: Role) {
        self.text = text
        self.role = role
    }

    var body: some View {
        if let narrowTileWidth {
            let fit = HomeTileText.fit(
                self.text, role: self.role, tileWidth: narrowTileWidth, dynamicTypeSize: self.dynamicTypeSize,
                bold: self.legibilityWeight == .bold, locale: Locale(identifier: Self.language)
            )
            Text(verbatim: fit.text)
                .font(self.font(size: fit.size))
                .lineSpacing(fit.leading)
                .padding(.bottom, fit.leading / 2)
                .accessibilityLabel(self.text)
        } else {
            Text(verbatim: self.text).font(self.usualFont)
        }
    }

    static let language = Bundle.main.preferredLocalizations.first ?? "en"

    private var usualFont: Font {
        switch self.role {
        case .name: ShellFont.tileName
        case .state: .subheadline.weight(.medium)
        case .line: .footnote
        }
    }

    private func font(size: CGFloat) -> Font {
        switch self.role {
        case .name: .custom(Self.nameFont, fixedSize: size)
        case .state: .system(size: size, weight: .medium)
        case .line: .system(size: size)
        }
    }

    // MARK: - Fitting

    private static let nameFont = "Comfortaa-Bold"

    /// The words and their size on a tile this wide. The sizes named here are for the default text
    /// size, and all of them scale with the owner's.
    static func fit(
        _ text: String, role: Role, tileWidth: CGFloat, dynamicTypeSize: DynamicTypeSize, bold: Bool, locale: Locale
    ) -> HomeTileFit.Fit {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        let room = tileWidth - 2 * ShellMetrics.tilePadding
        switch role {
        case .name:
            let size = UIFontMetrics(forTextStyle: .headline).scaledValue(for: 17, compatibleWith: traits)
            return HomeTileFit.fit(text, size: size, smallest: size * 15 / 17, available: room, locale: locale) {
                UIFont(name: Self.nameFont, size: $0) ?? .boldSystemFont(ofSize: $0)
            }
        case .state:
            let size = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits).pointSize
            let marker = UIFontMetrics(forTextStyle: .caption1)
                .scaledValue(for: HomeTileStateMetrics.markerSize, compatibleWith: traits)
            return HomeTileFit.fit(
                text, size: size, smallest: size * 12.75 / 15,
                available: room - marker - HomeTileStateMetrics.narrowGap, locale: locale
            ) { .systemFont(ofSize: $0, weight: bold ? .bold : .medium) }
        case .line:
            let size = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits).pointSize
            return HomeTileFit.fit(text, size: size, smallest: size, available: room, locale: locale) {
                .systemFont(ofSize: $0, weight: bold ? .semibold : .regular)
            }
        }
    }
}

nonisolated enum HomeTileStateMetrics {
    /// The dot or marker in front of a state.
    static let markerSize: CGFloat = 10
    static let gap: CGFloat = 6
    static let narrowGap: CGFloat = 4
}

/// A state's marker and its word. On a narrow tile the word can take two lines, and the marker
/// stays with the first.
struct HomeTileStateRow<Marker: View>: View {
    let word: String
    let color: Color
    var lines: Int?
    @ViewBuilder let marker: Marker
    @Environment(\.narrowTileWidth) private var narrowTileWidth

    var body: some View {
        HStack(
            alignment: self.narrowTileWidth == nil ? .center : .firstTextBaseline,
            spacing: self.narrowTileWidth == nil ? HomeTileStateMetrics.gap : HomeTileStateMetrics.narrowGap
        ) {
            self.marker
            HomeTileText(self.word, role: .state)
                .foregroundStyle(self.color)
                .tileLineLimit(self.lines)
                .fixedSize(horizontal: false, vertical: self.narrowTileWidth != nil || self.lines != nil)
        }
    }
}

extension View {
    /// A tile's smaller lines are held to a few on a wide tile. On a narrow one the same words take
    /// more lines, and all of them are shown.
    func tileLineLimit(_ lines: Int?) -> some View {
        self.modifier(TileLineLimit(lines: lines))
    }
}

private struct TileLineLimit: ViewModifier {
    let lines: Int?
    @Environment(\.narrowTileWidth) private var narrowTileWidth

    func body(content: Content) -> some View {
        content.lineLimit(self.narrowTileWidth == nil ? self.lines : nil)
    }
}
