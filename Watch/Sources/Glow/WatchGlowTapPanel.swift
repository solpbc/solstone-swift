// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit
import WatchKit

nonisolated enum WatchGlowMicPillState: Equatable, Sendable {
    case denied
    case unavailable
    case lost
}

struct WatchGlowTapPanel: View {
    let session: WatchGlowTapSession
    let size: CGSize
    /// The height of the clock's row, which the first four choices start below.
    let topInset: CGFloat
    let voiceAvailable: Bool
    let micPillState: WatchGlowMicPillState?
    @Binding var showingDeniedHelp: Bool
    let noteUsesSMILe: Bool
    let onSelect: (WatchGlowTapSelection) -> Bool
    let onReturnToVoice: () -> Void
    let onClose: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduced

    private let gap = 6.0
    private var isRoot: Bool { self.session.isAtRoot }
    private var heading: CGFloat { self.isRoot ? min(max(32, self.topInset), 42) : 44 }
    private var cardHeight: CGFloat {
        max(52, floor((self.size.height - self.heading - (self.isRoot ? 69 : 46)) / 2))
    }

    var body: some View {
        Group {
            if let note = self.session.confirmation {
                self.confirmationView(note)
            } else {
                VStack(spacing: 0) {
                    if let backTitle = self.session.currentBackLabel {
                        Button {
                            WKInterfaceDevice.current().play(.click)
                            self.session.back()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.caption.bold())
                                    .frame(width: 26, height: 26)
                                    .background(.white.opacity(0.16), in: Circle())
                                // The card's label trails off into the choices ("i'm with …"); as their title it doesn't need to.
                                Text(verbatim: backTitle.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "…"))))
                                    .font(.caption)
                                    .lineLimit(2)
                                    .minimumScaleFactor(0.65)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 54)
                        .buttonStyle(.plain)
                        .zIndex(2)
                        .accessibilityLabel(AppStrings.ios_glow_watch_tap_back_a11y())
                        .accessibilityValue(backTitle)
                        .accessibilityIdentifier("watchGlow.tap.back")
                    } else {
                        Color.clear.frame(height: self.heading)
                    }

                    ScrollView {
                        let items = self.session.choices
                        VStack(spacing: self.gap) {
                            if items.count >= 4 {
                                Grid(horizontalSpacing: self.gap, verticalSpacing: self.gap) {
                                    ForEach(0..<2, id: \.self) { row in
                                        GridRow {
                                            ForEach(0..<2, id: \.self) { column in
                                                self.choiceButton(items[row * 2 + column], tile: true)
                                            }
                                        }
                                    }
                                }
                            } else {
                                ForEach(items) { item in
                                    self.choiceButton(item, tile: false)
                                }
                            }

                            if self.isRoot {
                                if self.voiceAvailable {
                                    Button {
                                        self.onReturnToVoice()
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "mic.fill")
                                                .font(.caption)
                                                .foregroundStyle(.mint)
                                            Text(AppStrings.ios_glow_watch_tap_voice())
                                                .font(.footnote.weight(.medium))
                                                .lineLimit(2)
                                                .minimumScaleFactor(0.85)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                    }
                                    .padding(.top, 4)
                                    .accessibilityIdentifier("watchGlow.tap.returnToVoice")
                                } else if let micPillState = self.micPillState {
                                    self.micStateBanner(micPillState)
                                        .padding(.top, 4)
                                }

                                if !self.session.recent.isEmpty {
                                    Text(AppStrings.ios_glow_watch_tap_recent())
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.top, 4)
                                        .accessibilityAddTraits(.isHeader)

                                    ForEach(self.session.recent) { recentItem in
                                        Button {
                                            let selection = self.session.chooseRecent(recentItem, commit: false)
                                            if self.onSelect(selection) {
                                                self.session.commitSelection(selection)
                                                WKInterfaceDevice.current().play(.success)
                                            }
                                        } label: {
                                            self.recentRowLabel(recentItem)
                                        }
                                        .accessibilityLabel(recentItem.text)
                                        .accessibilityIdentifier("watchGlow.tap.recent")
                                    }
                                }
                            } else {
                                if items.count > 4 {
                                    ForEach(Array(items.dropFirst(4))) { item in
                                        self.choiceButton(item, tile: false)
                                    }
                                }

                                if self.voiceAvailable {
                                    Button {
                                        self.onReturnToVoice()
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "mic.fill")
                                                .font(.caption)
                                                .foregroundStyle(.mint)
                                            Text(AppStrings.ios_glow_watch_tap_voice())
                                                .font(.footnote.weight(.medium))
                                                .lineLimit(2)
                                                .minimumScaleFactor(0.85)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                    }
                                    .padding(.top, 6)
                                    .accessibilityIdentifier("watchGlow.tap.returnToVoice")
                                }
                            }
                        }
                        .buttonStyle(WatchGlowChoicePressStyle())
                        .padding(.horizontal, 12)
                        .padding(.bottom, 36)
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .id(self.session.path.map(\.id))
                }
            }
        }
        .frame(width: self.size.width, height: self.size.height)
        .foregroundStyle(.white)
        .onChange(of: self.session.wordsStore.purgeGeneration) { _, _ in
            self.session.syncWithWordsStore()
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: AppStrings.ios_glow_close_a11y(), self.onClose)
        .accessibilityActions {
            if self.voiceAvailable {
                Button(AppStrings.ios_glow_mode_voice_a11y(), action: self.onReturnToVoice)
            }
        }
    }

    private func confirmationView(_ note: String) -> some View {
        Group {
            if self.noteUsesSMILe && !self.reduced {
                Text(verbatim: note)
                    .foregroundStyle(.clear)
                    .accessibilityLabel(note)
                    .accessibilityIdentifier("watchGlow.tap.confirmation")
            } else {
                let noteColor = Color(red: 232.0 / 255.0, green: 248.0 / 255.0, blue: 243.0 / 255.0)
                let smilePt = max(12.0, 11.5 * max(self.size.width, self.size.height) / 200.0)
                Text(verbatim: note)
                    .font(self.typeSize.isAccessibilitySize
                        ? .system(.footnote, design: .serif).italic()
                        : .system(size: smilePt, weight: .regular, design: .serif).italic())
                    .foregroundStyle(noteColor.opacity(0.86))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .accessibilityIdentifier("watchGlow.tap.confirmation")
            }
        }
        .task(id: self.session.noteSeq) {
            AccessibilityNotification.Announcement(note).post()
            do { try await Task.sleep(for: .milliseconds(self.reduced ? 1100 : 1350)) }
            catch { return }
            guard self.session.confirmation == note else { return }
            withAnimation(self.reduced ? nil : .easeOut(duration: 0.2)) {
                self.session.confirmation = nil
            }
        }
    }

    @ViewBuilder
    private func micStateBanner(_ state: WatchGlowMicPillState) -> some View {
        let pillText: String = switch state {
        case .denied: AppStrings.ios_glow_watch_state_micdenied()
        case .unavailable: AppStrings.ios_glow_watch_state_micunavailable()
        case .lost: AppStrings.ios_glow_watch_state_miclost()
        }
        VStack(spacing: 4) {
            if state == .denied {
                Button {
                    WKInterfaceDevice.current().play(.click)
                    self.showingDeniedHelp.toggle()
                } label: {
                    self.pillLabel(pillText)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("watchGlow.micPill.denied")

                if self.showingDeniedHelp {
                    Text(AppStrings.ios_glow_watch_state_micdenied_help())
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.78))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .accessibilityIdentifier("watchGlow.micPill.deniedHelp")
                }
            } else {
                self.pillLabel(pillText)
                    .accessibilityIdentifier(
                        state == .lost ? "watchGlow.micPill.lost" : "watchGlow.micPill.unavailable"
                    )
            }
        }
    }

    private func pillLabel(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.white.opacity(0.86))
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .minimumScaleFactor(0.82)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(minHeight: 44)
            // A capsule at the usual height. A fixed radius keeps a taller pill's corners clear of its text.
            .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
            .padding(.horizontal, 10)
    }

    private func choiceButton(_ item: WatchGlowTapChoice, tile: Bool) -> some View {
        Button {
            if let selection = self.session.choose(item, commit: false) {
                if self.onSelect(selection) {
                    self.session.commitSelection(selection)
                    WKInterfaceDevice.current().play(.success)
                }
            } else {
                WKInterfaceDevice.current().play(.click)
            }
        } label: {
            if tile {
                VStack(spacing: 3) {
                    Image(systemName: item.symbol)
                        .font(.system(size: self.isRoot ? 21 : 17, weight: .medium))
                        .foregroundStyle(self.accent(for: item.category))
                        .accessibilityHidden(true)
                    Text(verbatim: item.tileLabel)
                        .font(.footnote.weight(.medium))
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.center)
                        .lineLimit(self.typeSize.isAccessibilitySize ? nil : 2)
                }
                .padding(.horizontal, 3)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: self.cardHeight, maxHeight: .infinity)
            } else {
                self.rowLabel(for: item)
            }
        }
        // Owner person rows announce the name alone; portrait/initials stay decorative.
        .accessibilityLabel(item.displayLabel)
        .accessibilityIdentifier("watchGlow.tap.choice.\(item.canonicalID)")
    }

    private func accent(for category: WatchGlowTappedCategory) -> Color {
        switch category {
        case .feel: Color(red: 1.0, green: 0.56, blue: 0.64)
        case .body: .mint
        case .moment: .orange
        case .mind: .cyan
        }
    }

    private func rowLabel(for item: WatchGlowTapChoice) -> some View {
        HStack(spacing: 7) {
            if let dynamicWord = item.dynamicWord, dynamicWord.kind == .person {
                self.personAvatar(word: dynamicWord)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: item.symbol)
                    .font(.caption)
                    .foregroundStyle(.mint)
                    .frame(width: 20)
                    .accessibilityHidden(true)
            }
            Text(verbatim: item.displayLabel)
                .font(.footnote)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    private func recentRowLabel(_ item: WatchGlowRecentNote) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.caption)
                .foregroundStyle(.mint)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(verbatim: item.text)
                .font(.footnote)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    @ViewBuilder
    private func personAvatar(word: GlowTypedWord) -> some View {
        if let photoData = self.session.wordsStore.portraitData(for: word.word),
           let image = UIImage(data: photoData) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 26, height: 26)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.24), lineWidth: 0.6))
        } else {
            let color = Self.initialsColor(for: word.word)
            let initial = Self.initial(for: word.display)
            Text(verbatim: initial)
                .font(.footnote.bold())
                .foregroundStyle(.black)
                .frame(width: 26, height: 26)
                .background(color, in: Circle())
        }
    }

    private static func initial(for display: String) -> String {
        let trimmed = display.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    private static func initialsColor(for normalizedWord: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.96, green: 0.69, blue: 0.56),
            Color(red: 0.66, green: 0.87, blue: 0.78),
            Color(red: 0.95, green: 0.82, blue: 0.56),
            Color(red: 0.70, green: 0.81, blue: 0.95),
            Color(red: 0.93, green: 0.68, blue: 0.79),
            Color(red: 0.78, green: 0.88, blue: 0.64),
        ]
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in normalizedWord.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

private struct WatchGlowChoicePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let tile = RoundedRectangle(cornerRadius: 18, style: .continuous)
        configuration.label
            .background(.black.opacity(0.40), in: tile)
            .background(.white.opacity(configuration.isPressed ? 0.48 : 0.23), in: tile)
            .overlay(tile.strokeBorder(.white.opacity(0.14), lineWidth: 0.6))
            .contentShape(tile)
    }
}
