// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

nonisolated enum JournalComputer: String, CaseIterable {
    case mac = "macos"
    case windows
    case linux

    var installURL: URL {
        URL(string: "https://solstone.app/install#\(self.rawValue)")!
    }

    @MainActor var label: String {
        switch self {
        case .mac: AppStrings.ios_onboarding_mac()
        case .windows: AppStrings.ios_onboarding_windows()
        case .linux: AppStrings.ios_onboarding_linux()
        }
    }
}

struct CreateJournalButton: View {
    @State private var showingPicker = false

    var body: some View {
        Button(AppStrings.ios_onboarding_newjournal()) {
            self.showingPicker = true
        }
        .accessibilityIdentifier("journalSetup.setOneUp")
        .sheet(isPresented: self.$showingPicker) {
            JournalComputerPicker()
        }
    }
}

private struct JournalComputerPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selection: JournalComputer?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Text(AppStrings.ios_onboarding_computer())
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(JournalComputer.allCases, id: \.self) { computer in
                        Button {
                            self.selection = computer
                        } label: {
                            HStack {
                                Text(computer.label)
                                if self.selection == computer {
                                    Image(systemName: "checkmark").accessibilityHidden(true)
                                }
                            }
                        }
                        .buttonStyle(JournalSetupSecondaryButtonStyle())
                        .accessibilityAddTraits(self.selection == computer ? .isSelected : [])
                        .accessibilityIdentifier("journalSetup.computer.\(computer.rawValue)")
                    }
                    if let computer = self.selection {
                        let url = computer.installURL
                        Text(url.absoluteString)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        ShareLink(item: url) {
                            Label(SourceVocabulary.journalSetupShareLink, systemImage: "square.and.arrow.up")
                        }
                        .id(computer)
                        .buttonStyle(JournalSetupPrimaryButtonStyle())
                        .accessibilityIdentifier("journalSetup.shareLink")
                        Button(SourceVocabulary.journalSetupOpenPage) {
                            self.openURL(url)
                        }
                        .buttonStyle(JournalSetupSecondaryButtonStyle())
                        .accessibilityIdentifier("journalSetup.openPage")
                    }
                }
                .frame(maxWidth: 480)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .background(Color.deckGround.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppStrings.ios_home_done()) { self.dismiss() }
                        .accessibilityIdentifier("journalSetup.dismiss")
                }
            }
        }
    }
}

/// Layout policy for the two setup doors.
nonisolated enum JournalSetupLayout {
    /// Narrowest container width at which the two doors sit side by side without
    /// wrapping their primary action labels. Below this they stack vertically even
    /// in a regular horizontal size class (for example, a narrow split detail pane).
    static let sideBySideMinimumWidth: CGFloat = 540

    static func laysOutSideBySide(
        horizontalSizeClass: UserInterfaceSizeClass?,
        dynamicTypeSize: DynamicTypeSize,
        containerWidth: CGFloat
    ) -> Bool {
        guard horizontalSizeClass == .regular, !dynamicTypeSize.isAccessibilitySize else {
            return false
        }
        return containerWidth == 0 || containerWidth >= Self.sideBySideMinimumWidth
    }
}

/// The one way to get from no journal to a journal, drawn the same everywhere it appears:
/// the setup pane, the journal pane and status.
///
/// Creation first, then connection, in the deck's own tile language: set one up, or connect the
/// one you have. Then the data line, said once. The caller supplies the connect control,
/// because where pairing opens differs by surface (a pushed screen, the pair-flow router);
/// this view gives it the door's button style.
struct JournalSetupRoute<PairControl: View>: View {
    /// Whether to lead with the generic mark. Off where the surface's own title already is the
    /// mark (the journal pane), so the mark never appears twice.
    var showsMark: Bool = true
    @ViewBuilder var pairControl: () -> PairControl

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var containerWidth: CGFloat = 0

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 12) {
                if self.showsMark {
                    JournalMarkView(identity: .generic, side: 40)
                }
                Text(SourceVocabulary.journalSetupLead)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("journalSetup.lead")
            }

            self.doors

            Text(SourceVocabulary.journalSetupDataLine)
                .font(.footnote)
                .foregroundStyle(Color.inkSoft)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("journalSetup.dataLine")
        }
        .frame(maxWidth: 560)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { self.containerWidth = $0 }
    }

    /// Side by side where there is room for both; stacked on a phone, in narrow split
    /// detail panes, and at accessibility sizes.
    @ViewBuilder
    private var doors: some View {
        if JournalSetupLayout.laysOutSideBySide(
            horizontalSizeClass: self.horizontalSizeClass,
            dynamicTypeSize: self.dynamicTypeSize,
            containerWidth: self.containerWidth
        ) {
            HStack(alignment: .top, spacing: ShellMetrics.gutter) {
                self.newJournalDoor
                self.haveOneDoor
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(spacing: ShellMetrics.gutter) {
                self.newJournalDoor
                self.haveOneDoor
            }
        }
    }

    private var newJournalDoor: some View {
        JournalSetupDoor(
            glyph: "desktopcomputer",
            title: SourceVocabulary.journalSetupNewTitle,
            subline: nil,
            identifier: "journalSetup.newDoor"
        ) {
            CreateJournalButton()
                .buttonStyle(JournalSetupPrimaryButtonStyle())
        }
    }

    private var haveOneDoor: some View {
        JournalSetupDoor(
            glyph: "qrcode.viewfinder",
            title: SourceVocabulary.journalSetupHaveOneTitle,
            subline: SourceVocabulary.journalSetupHaveOneSubline,
            identifier: "journalSetup.haveOneDoor"
        ) {
            self.pairControl()
                .buttonStyle(JournalSetupSecondaryButtonStyle())
        }
    }
}

/// One door: a deck-tile card with a glyph, a name, an optional sub-line, and its actions
/// pinned to the bottom so two doors side by side line their buttons up.
private struct JournalSetupDoor<Actions: View>: View {
    let glyph: String
    let title: String
    let subline: String?
    let identifier: String
    @ViewBuilder var actions: () -> Actions

    @ScaledMetric(relativeTo: .headline) private var glyphSize: CGFloat = 22

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: self.glyph)
                .font(.system(size: self.glyphSize, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(self.title)
                    .font(ShellFont.tileName)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let subline = self.subline {
                    Text(subline)
                        .font(.footnote)
                        .foregroundStyle(Color.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            VStack(spacing: 8) {
                self.actions()
            }
        }
        .padding(ShellMetrics.surfacePadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.deckSurface, in: ShellMetrics.tileShape)
        .overlay {
            ShellMetrics.tileShape.stroke(Color.deckHairline, lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(self.identifier)
    }
}

/// The brand button: ink on sol orange, 7.08:1 in either appearance.
/// Disabled, it drops the orange so it can't be mistaken for the next step.
struct JournalSetupPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(self.isEnabled ? Color.inkOnBrand : Color.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 48)
            .padding(.horizontal, 12)
            .background(Capsule().fill(self.isEnabled
                ? Color.solOrange.opacity(configuration.isPressed ? 0.8 : 1)
                : Color.secondary.opacity(0.15)))
            .contentShape(Capsule())
    }
}

/// The quieter button beside it: ink on the raised surface, with an edge you can see.
struct JournalSetupSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 48)
            .padding(.horizontal, 12)
            .background(Capsule().fill(Color.deckSurfaceRaised.opacity(configuration.isPressed ? 0.6 : 1)))
            .overlay(Capsule().stroke(Color.primary.opacity(0.22), lineWidth: 1))
            .contentShape(Capsule())
    }
}

/// The connect control's label. The door above it already says "i already have one".
struct JournalSetupPairLabel: View {
    var body: some View {
        Text(SourceVocabulary.journalLivesConnectAction)
    }
}
