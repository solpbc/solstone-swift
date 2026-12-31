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
    @Environment(ShellNavModel.self) private var nav: ShellNavModel?
    @State private var showingPicker = false
    @State private var holdsSetupModal = false
    private let identifier: String

    init(identifier: String = "journalSetup.setOneUp") {
        self.identifier = identifier
    }

    private func setModalHeld(_ held: Bool) {
        guard self.holdsSetupModal != held else { return }
        self.holdsSetupModal = held
        if held {
            self.nav?.beginSetupModal()
        } else {
            self.nav?.endSetupModal()
        }
    }

    var body: some View {
        Button(AppStrings.ios_onboarding_newjournal()) {
            self.setModalHeld(true)
            self.showingPicker = true
        }
        .accessibilityIdentifier(self.identifier)
        .sheet(isPresented: self.$showingPicker, onDismiss: {
            self.setModalHeld(false)
        }) {
            JournalComputerPicker()
        }
        .onChange(of: self.showingPicker) { _, isShowing in
            if !isShowing {
                self.setModalHeld(false)
            }
        }
        .onDisappear {
            self.setModalHeld(false)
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
                        let isSelected = self.selection == computer
                        Button {
                            self.selection = computer
                        } label: {
                            HStack(spacing: 12) {
                                ComputerPlatformIcon(computer: computer, selected: isSelected)
                                Text(computer.label)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.6)
                                Spacer(minLength: 8)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.solOrangeAdaptive)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 6)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(JournalSetupSecondaryButtonStyle())
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
    var createIdentifier = "journalSetup.setOneUp"
    @ViewBuilder var pairControl: () -> PairControl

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
    }

    private var doors: some View {
        VStack(spacing: ShellMetrics.gutter) {
            self.newJournalDoor
            self.haveOneDoor
        }
    }

    private var newJournalDoor: some View {
        JournalSetupDoor(
            glyph: "desktopcomputer",
            title: SourceVocabulary.journalSetupNewTitle,
            subline: nil,
            identifier: "journalSetup.newDoor"
        ) {
            CreateJournalButton(identifier: self.createIdentifier)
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
                ShellTitle(self.title)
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

/// A capsule up to two lines tall. Past that a true capsule's round ends would cut across the words.
private enum JournalSetupButtonShape {
    static let shape = RoundedRectangle(cornerRadius: 32, style: .continuous)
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
            .background(JournalSetupButtonShape.shape.fill(self.isEnabled
                ? Color.solOrange.opacity(configuration.isPressed ? 0.8 : 1)
                : Color.secondary.opacity(0.15)))
            .contentShape(JournalSetupButtonShape.shape)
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
            .background(JournalSetupButtonShape.shape.fill(Color.deckSurfaceRaised.opacity(configuration.isPressed ? 0.6 : 1)))
            .overlay(JournalSetupButtonShape.shape.stroke(Color.primary.opacity(0.22), lineWidth: 1))
            .contentShape(JournalSetupButtonShape.shape)
    }
}

/// The connect control's label. The door above it already says "i already have one".
struct JournalSetupPairLabel: View {
    var body: some View {
        Text(SourceVocabulary.journalLivesConnectAction)
    }
}

@MainActor
enum LocalWaiting {
    static func title(_ count: Int, known: Bool) -> String {
        guard let display = WatchAwareBacklog(count, known: known).countText else {
            return AppStrings.ios_onboarding_ondevice()
        }
        return AppStrings.ios_onboarding_localwaiting(known ? count : max(2, count), display)
    }
}

struct ComputerPlatformIcon: View {
    let computer: JournalComputer
    let selected: Bool

    var body: some View {
        let ink = self.selected ? Color.inkOnBrand : Color.platformBadgeInk
        let surface = self.selected ? Color.solOrange : Color.platformBadgeSurface
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(surface)
            self.glyph(ink: ink)
                .frame(width: 20, height: 20)
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func glyph(ink: Color) -> some View {
        switch self.computer {
        case .mac:
            MacCommandIconShape()
                .stroke(ink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
        case .windows:
            WindowsPanesIconShape()
                .stroke(ink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
        case .linux:
            ZStack {
                LinuxTuxOutlineShape()
                    .stroke(ink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                LinuxTuxBellyShape()
                    .stroke(ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                LinuxTuxBeakShape()
                    .stroke(ink, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                LinuxTuxFeetShape()
                    .stroke(ink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                LinuxTuxEyesShape()
                    .fill(ink)
            }
        }
    }
}

/// 24×24 geometric Command emblem (`⌘`), optically matched with Windows and Linux marks.
private struct MacCommandIconShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: rect.minX + x * sx, y: rect.minY + y * sy, width: w * sx, height: h * sy)
        }
        let rad = 2.5 * min(sx, sy)
        var path = Path()
        path.addRect(r(9, 9, 6, 6))
        path.addPath(UnevenRoundedRectangle(
            topLeadingRadius: rad, bottomLeadingRadius: rad, bottomTrailingRadius: 0, topTrailingRadius: rad
        ).path(in: r(4, 4, 5, 5)))
        path.addPath(UnevenRoundedRectangle(
            topLeadingRadius: rad, bottomLeadingRadius: 0, bottomTrailingRadius: rad, topTrailingRadius: rad
        ).path(in: r(15, 4, 5, 5)))
        path.addPath(UnevenRoundedRectangle(
            topLeadingRadius: rad, bottomLeadingRadius: rad, bottomTrailingRadius: rad, topTrailingRadius: 0
        ).path(in: r(4, 15, 5, 5)))
        path.addPath(UnevenRoundedRectangle(
            topLeadingRadius: 0, bottomLeadingRadius: rad, bottomTrailingRadius: rad, topTrailingRadius: rad
        ).path(in: r(15, 15, 5, 5)))
        return path
    }
}

/// 24×24 rounded 4-pane window grid (`2×2`).
private struct WindowsPanesIconShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        let corner = CGSize(width: 1.5 * sx, height: 1.5 * sy)
        var path = Path()
        for origin in [(3.5, 3.5), (13.5, 3.5), (3.5, 13.5), (13.5, 13.5)] as [(CGFloat, CGFloat)] {
            path.addRoundedRect(
                in: CGRect(x: rect.minX + origin.0 * sx, y: rect.minY + origin.1 * sy, width: 7 * sx, height: 7 * sy),
                cornerSize: corner
            )
        }
        return path
    }
}

/// 24×24 minimal Tux penguin silhouette outline.
private struct LinuxTuxOutlineShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: p(12, 3.2))
        path.addCurve(to: p(7.8, 7.5), control1: p(9.4, 3.2), control2: p(7.8, 5.0))
        path.addCurve(to: p(7.0, 10.3), control1: p(7.8, 8.5), control2: p(7.6, 9.3))
        path.addCurve(to: p(5.4, 15.5), control1: p(6.0, 12.0), control2: p(5.4, 13.8))
        path.addCurve(to: p(9.1, 19.9), control1: p(5.4, 17.9), control2: p(7.0, 19.6))
        path.addLine(to: p(14.9, 19.9))
        path.addCurve(to: p(18.6, 15.5), control1: p(17.0, 19.6), control2: p(18.6, 17.9))
        path.addCurve(to: p(17.0, 10.3), control1: p(18.6, 13.8), control2: p(18.0, 12.0))
        path.addCurve(to: p(16.2, 7.5), control1: p(16.4, 9.3), control2: p(16.2, 8.5))
        path.addCurve(to: p(12.0, 3.2), control1: p(16.2, 5.0), control2: p(14.6, 3.2))
        path.closeSubpath()
        return path
    }
}

private struct LinuxTuxBellyShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: p(9.1, 14.3))
        path.addCurve(to: p(12.0, 11.1), control1: p(9.1, 12.5), control2: p(10.3, 11.1))
        path.addCurve(to: p(14.9, 14.3), control1: p(13.7, 11.1), control2: p(14.9, 12.5))
        path.addCurve(to: p(12.0, 17.8), control1: p(14.9, 16.5), control2: p(13.8, 17.8))
        path.addCurve(to: p(9.1, 14.3), control1: p(10.2, 17.8), control2: p(9.1, 16.5))
        path.closeSubpath()
        return path
    }
}

private struct LinuxTuxEyesShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        var path = Path()
        path.addEllipse(in: CGRect(x: rect.minX + 9.6 * sx, y: rect.minY + 6.4 * sy, width: 1.6 * sx, height: 1.6 * sy))
        path.addEllipse(in: CGRect(x: rect.minX + 12.8 * sx, y: rect.minY + 6.4 * sy, width: 1.6 * sx, height: 1.6 * sy))
        return path
    }
}

private struct LinuxTuxBeakShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: p(10.8, 9.2))
        path.addLine(to: p(12.0, 10.2))
        path.addLine(to: p(13.2, 9.2))
        return path
    }
}

private struct LinuxTuxFeetShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: p(7.6, 20.6))
        path.addLine(to: p(10.3, 20.6))
        path.move(to: p(13.7, 20.6))
        path.addLine(to: p(16.4, 20.6))
        return path
    }
}

struct JournalPrerequisite: View {
    nonisolated enum PresentationStyle {
        case standalone
        case embedded
    }

    @Environment(\.pushShellDestination) private var pushDestination
    @Environment(PairFlowRouter.self) private var pairFlowRouter: PairFlowRouter?
    @Environment(\.openJournalSetupAction) private var openSetup
    var history = false
    var style: PresentationStyle = .standalone
    /// Set when the host view itself was pushed via a value-less `NavigationLink` (such as
    /// `OnThisPhoneItemDetailView`), so Connect pushes via a matching value-less `NavigationLink`
    /// instead of mutating a typed `NavigationStack` path underneath it.
    var usesInlineNavigationLink = false

    private var canConnect: Bool {
        self.usesInlineNavigationLink
            || self.pushDestination != nil
            || self.pairFlowRouter != nil
            || self.openSetup != nil
    }

    private func openConnect() {
        if let pushDestination {
            pushDestination(.pairFlow)
        } else if let pairFlowRouter {
            pairFlowRouter.present(.ceremony)
        } else {
            self.openSetup?()
        }
    }

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 12) {
            Label(
                self.history ? AppStrings.ios_onboarding_range() : AppStrings.ios_onboarding_dependency(),
                systemImage: "book.closed"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("journalSetup.prerequisite")

            if self.canConnect {
                VStack(spacing: 10) {
                    CreateJournalButton(identifier: "journalSetup.prerequisite.createJournal")
                        .buttonStyle(JournalSetupPrimaryButtonStyle())
                    if self.usesInlineNavigationLink {
                        NavigationLink {
                            InlinePairFlowDestination()
                        } label: {
                            Text(AppStrings.ios_addmore_fallback_unpaired_action())
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(JournalSetupSecondaryButtonStyle())
                        .accessibilityIdentifier("journalSetup.prerequisite.connectJournal")
                    } else {
                        Button {
                            self.openConnect()
                        } label: {
                            Text(AppStrings.ios_addmore_fallback_unpaired_action())
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(JournalSetupSecondaryButtonStyle())
                        .accessibilityIdentifier("journalSetup.prerequisite.connectJournal")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        switch self.style {
        case .standalone:
            content
                .padding(ShellMetrics.surfacePadding)
                .background(Color.deckSurface, in: ShellMetrics.cardShape)
                .overlay {
                    ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
                }
        case .embedded:
            content
        }
    }
}

private struct InlinePairFlowDestination: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(TunnelManager.self) private var tunnelManager

    var body: some View {
        PairFlowView(
            onBack: { self.dismiss() },
            onComplete: {
                OwnerPairingCompletion.completeOwnerPairing(tunnelManager: self.tunnelManager)
                self.dismiss()
            }
        )
    }
}

/// Read the same transfer totals as Home, including held and paused memories.
/// Optional holders let standalone recovery flows omit an unavailable total.
struct ConfirmationWaiting: View {
    @Environment(AppConfig.self) private var config
    @Environment(MobileSegmentTransferHolder.self) private var mobile: MobileSegmentTransferHolder?
    @Environment(WatchUploaderHolder.self) private var watch: WatchUploaderHolder?
    @Environment(ShareTransferHolder.self) private var share: ShareTransferHolder?
    @Environment(CalendarTransferHolder.self) private var calendar: CalendarTransferHolder?
    @Environment(ObsidianTransferHolder.self) private var obsidian: ObsidianTransferHolder?
    @Environment(SafariSourceModel.self) private var safari: SafariSourceModel?
    @Environment(ScreenshotsSourceHandle.self) private var screenshots: ScreenshotsSourceHandle?
    @Environment(FoldersSourceHandle.self) private var folders: FoldersSourceHandle?
    #if SOLSTONE_PHOTOS_LIBRARY
    @Environment(PhotosLibrarySourceHandle.self) private var photos: PhotosLibrarySourceHandle?
    #endif

    private var pending: Int? {
        guard let mobile, mobile.waitingIsKnown, let watch, let share, self.safari?.waitingIsKnown != false else { return nil }
        #if SOLSTONE_PHOTOS_LIBRARY
        let photoCount = self.photos?.source.outboxWaitingCount ?? 0
        #else
        let photoCount = 0
        #endif
        return uploadTotals(
            mobileSegment: mobile, watch: watch, share: share, calendar: self.calendar,
            safari: self.safari, obsidian: self.obsidian,
            screenshotsPending: self.screenshots?.source.waitingCount ?? 0,
            photosPending: photoCount, foldersPending: self.folders?.source.waitingCount ?? 0,
            glowPending: self.config.glowSession?.pendingCount ?? 0
        ).pending
    }

    var body: some View {
        if self.pending != 0 {
            VStack(alignment: .leading, spacing: 4) {
                if let pending {
                    Text(LocalWaiting.title(pending, known: true)).font(.headline)
                }
                Text(AppStrings.ios_onboarding_syncmark()).font(.callout)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("pairFlow.waiting")
        }
    }
}
