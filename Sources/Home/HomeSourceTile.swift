// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

nonisolated enum HomeSourceTileControl: Equatable {
    case none
    case toggle
}

/// The deck tile.
///
/// Composition is the approved mock's, which the shipped build had flattened to a
/// name, a switch and a state word: glyph and control on the top line, then the
/// source's name, then the state (dot + word), then the state's own sub-line. The
/// sub-line is `SourceState.subtext(...)` — it already existed in the vocabulary and
/// simply was not being drawn, which is what left every tile two lines tall and the
/// grid ragged.
///
/// Every tile fills its row (`maxHeight: .infinity`), so a row of tiles is one band
/// rather than a set of differently-sized cards top-aligned against each other.
struct HomeSourceTile: View {
    let source: Source
    let route: SourceRoute
    let control: HomeSourceTileControl
    var isOn: Binding<Bool> = .constant(false)
    var otherDevices: [KnownSources.Device] = []
    var now = Date.distantPast
    var switchDisabled: Bool = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(ShellNavModel.self) private var nav
    @ScaledMetric(relativeTo: .headline) private var glyphSize: CGFloat = 20

    var body: some View {
        Button {
            self.nav.selectFromDeck(ShellDestination.source(self.route))
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                self.topLine
                self.caption
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(ShellMetrics.tilePadding)
            // The tile is far larger than the floor in every real layout; stating the
            // floor keeps that true at the smallest text size and smallest window.
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(ShellMetrics.tileShape)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(self.source.displayName)
        .accessibilityValue(self.tileAccessibilityValue)
        .accessibilityIdentifier("dayHome.tile.\(self.source.id)")
        .background(self.isNeedsAttention ? Color.attentionSurface : Color.deckSurface, in: ShellMetrics.tileShape)
        .overlay {
            ShellMetrics.tileShape.stroke(
                self.isNeedsAttention ? Color.attentionBorder : Color.deckHairline,
                lineWidth: self.isNeedsAttention ? 1.25 : 0.5
            )
        }
        .hoverEffect(.highlight)
    }

    private var isNeedsAttention: Bool {
        self.source.state == .needsAttention && self.otherDevices.isEmpty
    }

    /// The tile's accessible value: state word plus subtext override for observer or for any source in needs attention with an override, state word alone otherwise.
    static func accessibilityValue(for source: Source) -> String {
        if source.kind == .observer, let subtextOverride = source.subtextOverride {
            return AppStrings.ios_frame_homesourcetile_n66("\(source.state.label)", "\(subtextOverride)")
        }
        if source.state == .needsAttention, let subtextOverride = source.subtextOverride {
            return AppStrings.ios_frame_homesourcetile_n66("\(source.state.label)", "\(subtextOverride)")
        }
        return source.state.label
    }

    private var tileAccessibilityValue: String {
        guard let device = otherDevices.first, let entry = device.sources.first else { return Self.accessibilityValue(for: source) }
        return AppStrings.ios_frame_homesourcetile_n66(SharedSourceCopy.heading(otherDevices.count),
            SharedSourceCopy.line(device: device, entry: entry, spoken: true, now: now))
    }

    /// Glyph and control share the top line. At accessibility sizes the control drops
    /// below the glyph rather than squeezing it.
    @ViewBuilder
    private var topLine: some View {
        if self.dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                self.glyph
                switch self.control {
                case .none:
                    EmptyView()
                case .toggle:
                    self.switchSlot
                }
            }
        } else {
            HStack(alignment: .top, spacing: 8) {
                self.glyph
                Spacer(minLength: 4)
                switch self.control {
                case .none:
                    EmptyView()
                case .toggle:
                    self.switchSlot
                }
            }
            // Every tile reserves the switch's row, with or without a switch, so the names
            // below line up across a row instead of dropping wherever a switch happens to sit.
            .frame(minHeight: ShellMetrics.tileTopLineHeight, alignment: .top)
        }
    }

    private var glyph: some View {
        Image(systemName: self.source.kind.glyph)
            .font(.system(size: self.glyphSize, weight: .medium))
            .foregroundStyle(self.glyphTint)
            .symbolRenderingMode(.hierarchical)
            .accessibilityHidden(true)
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 4) {
            HomeTileText(self.source.displayName, role: .name)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            if let device = otherDevices.first, let entry = device.sources.first {
                SharedSourceHeading(count: otherDevices.count)
                SharedSourceTileLine(device: device, entry: entry, now: now)
            } else {
                HomeTileStateRow(word: self.source.state.label, color: self.stateLabelColor) {
                    HomeSourceStateDot(state: self.source.state)
                }
                if self.source.showsSubtext, let subtext = self.subtext {
                    HomeTileText(subtext, role: .line)
                        .foregroundStyle(self.isNeedsAttention ? AnyShapeStyle(Color.inkSoft) : AnyShapeStyle(.secondary))
                        .tileLineLimit(self.dynamicTypeSize.isAccessibilitySize ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// An override only earns the sub-line if it says something the state word did
    /// not. `screen` supplies `off` as its own override, which under the state word
    /// `off` renders the tile as "off / off"; a sub-line that restates the line above
    /// it is noise, so it falls through to the state's own compact text or the starter
    /// tile's plain description of what it takes in.
    nonisolated static func tileSubtext(for source: Source) -> String? {
        if let override = source.subtextOverride, override != source.state.label {
            return override
        }
        if let compact = source.state.compactSubtext(activeSubtext: source.activeSubtext) {
            return compact
        }
        switch source.state {
        case .off, .readyToSetUp:
            return Self.starterSubline(for: source.kind)
        case .enrolling, .checking, .active, .paused, .needsAttention:
            return nil
        }
    }

    nonisolated static func starterSubline(for kind: SourceKind) -> String? {
        switch kind {
        case .observer:
            AppStrings.ios_home_tile_subline_audio()
        case .screencast:
            AppStrings.ios_home_tile_subline_screen()
        case .location:
            AppStrings.ios_home_tile_subline_location()
        case .watch, .calendar, .safari, .obsidian, .screenshots, .photos, .folders:
            nil
        }
    }

    private var subtext: String? {
        Self.tileSubtext(for: self.source)
    }

    @ViewBuilder
    private var switchSlot: some View {
        Toggle("", isOn: self.isOn)
            .labelsHidden()
            .tint(.solOrange)
            .frame(minWidth: 44, minHeight: 44)
            .disabled(self.switchDisabled)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isToggle)
            .accessibilityLabel(self.source.displayName)
            .accessibilityValue(Self.accessibilityValue(for: self.source))
            .accessibilityIdentifier("dayHome.tile.\(self.source.id).toggle")
    }

    /// The glyph carries the source's liveness: lit while it is taking something in,
    /// quiet otherwise. It is the same information the dot carries, at the size the
    /// eye lands on first.
    private var glyphTint: Color {
        switch self.source.state {
        case .active, .enrolling:
            .solOrangeAdaptive
        case .needsAttention:
            .attentionInk
        case .off, .paused, .readyToSetUp, .checking:
            .secondary
        }
    }

    private var stateLabelColor: Color {
        switch self.source.state {
        case .readyToSetUp:
            self.colorScheme == .dark ? .primary : .textOrangeAA
        case .active, .enrolling:
            .primary
        case .needsAttention:
            .attentionInk
        case .off, .checking, .paused:
            .secondary
        }
    }
}

/// `import` and `add more` are destinations, not sources: no state word and no
/// control, per the shell contract. They share the source tile's shape and rhythm so
/// the deck reads as one grid.
private struct HomeDestinationTile: View {
    let glyph: String
    let title: String
    let subline: String
    let badgeVisible: Bool
    let identifier: String
    /// An empty slot rather than a thing the owner has: drawn as a dashed outline on
    /// the ground, so `add more` never reads as a sixth source at a glance.
    var isSlot: Bool = false
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .headline) private var glyphSize: CGFloat = 20

    var body: some View {
        Button(action: self.action) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: self.glyph)
                    .font(.system(size: self.glyphSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    // The same top line as a source tile, so `import` and `add more` line up with it.
                    .frame(minHeight: ShellMetrics.tileTopLineHeight, alignment: .top)
                    .overlay(alignment: .topTrailing) {
                        if self.badgeVisible {
                            Circle()
                                .fill(Color.solOrange)
                                .frame(width: 8, height: 8)
                                .offset(x: 6, y: -2)
                        }
                    }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HomeTileText(self.title, role: .name)
                        .foregroundStyle(.primary)
                    HomeTileText(self.subline, role: .line)
                        // A slot has no fill, so its subline sits straight on the sun arc's
                        // ground: `.secondary` measured 2.8:1 on the light true-dark ground
                        // and over the sun. 85 % primary also clears the selected deeper
                        // light night ground while keeping the empty-slot distinction.
                        .foregroundStyle(self.isSlot ? AnyShapeStyle(Color.primary.opacity(0.85)) : AnyShapeStyle(.secondary))
                        .tileLineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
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
        .background(self.isSlot ? Color.clear : Color.deckSurface, in: ShellMetrics.tileShape)
        .overlay {
            if self.isSlot {
                // Ink, not the hairline: the slot sits straight on the sun arc's ground, and the
                // hairline vanished on the night ground.
                ShellMetrics.tileShape.stroke(
                    Color.primary.opacity(0.38),
                    style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])
                )
            } else {
                ShellMetrics.tileShape.stroke(Color.deckHairline, lineWidth: 0.5)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(self.title)
        .accessibilityValue(self.subline)
        .accessibilityIdentifier(self.identifier)
        .hoverEffect(.highlight)
    }
}

struct HomeAddMoreTile: View {
    var badgeVisible: Bool
    let onTap: () -> Void

    var body: some View {
        HomeDestinationTile(
            glyph: "plus",
            title: SourceVocabulary.addMoreTitle,
            subline: SourceVocabulary.addMoreSubline,
            badgeVisible: self.badgeVisible,
            identifier: "dayHome.sourcesEntry",
            isSlot: true,
            action: self.onTap
        )
    }
}

nonisolated enum HomeImportTileSignal: Equatable, Sendable {
    case idle
    case waiting(detail: String)
    case paused(detail: String)
    case sending(detail: String)
    case checking(detail: String)
    case readyToReview(detail: String)
    case reviewExpired(detail: String)
    case needsAttention(detail: String)

    var statusWord: String? {
        switch self {
        case .idle: nil
        case .waiting: AppStrings.ios_app_importtilewaiting()
        case .paused: AppStrings.ios_app_importtilepaused()
        case .sending: AppStrings.ios_app_sending()
        case .checking: AppStrings.ios_app_importtilechecking()
        case .readyToReview: AppStrings.ios_app_importtilereadytoreview()
        case .reviewExpired: AppStrings.ios_app_importexpired()
        case .needsAttention: AppStrings.ios_transfer_needsattention()
        }
    }

    var detailText: String {
        switch self {
        case .idle: SourceVocabulary.importSubline
        case .waiting(let detail), .paused(let detail), .sending(let detail), .checking(let detail), .readyToReview(let detail), .reviewExpired(let detail), .needsAttention(let detail):
            detail
        }
    }

    var accessibilityLabel: String {
        guard let statusWord = self.statusWord else {
            return SourceVocabulary.importTitle
        }
        return AppStrings.ios_app_importtilespoken(statusWord, self.detailText)
    }

    var accessibilityValue: String {
        self.statusWord == nil ? SourceVocabulary.importSubline : ""
    }

    var uiTestSignalName: String {
        switch self {
        case .idle: "idle"
        case .waiting: "waiting"
        case .paused: "paused"
        case .sending: "sending"
        case .checking: "checking"
        case .readyToReview: "readyToReview"
        case .reviewExpired: "reviewExpired"
        case .needsAttention: "needsAttention"
        }
    }

    private static func resumableProgressDetail(
        progress: TransferResumableProgress,
        otherQueuedCount: Int
    ) -> String {
        let sent = ImportByteFormat.bytes(progress.bytesSent)
        let total = ImportByteFormat.bytes(progress.bytesTotal)
        if otherQueuedCount > 0 {
            return AppStrings.ios_app_importtileprogressmore(otherQueuedCount, sent, total)
        }
        return AppStrings.ios_app_importtileprogress(sent, total)
    }

    /// Worst-signal-wins resolution for the Home `import` tile:
    /// `needs attention` > `ready to review` > `checking` / `sending` > `paused` > `waiting` > remote uploading > `expired` > `idle`.
    static func resolve(
        failedCount: Int,
        readyToReviewCount: Int,
        reviewExpiredCount: Int,
        inFlightCount: Int,
        pendingCount: Int,
        activeItems: [ShareImportActiveItem],
        isOfflineOrUnpaired: Bool,
        remoteOnlyStagedReviews: [SourcesCatalogPayload.StagedReview] = [],
        remoteActiveUploadsCount: Int = 0
    ) -> HomeImportTileSignal {
        if failedCount > 0 {
            let matching = activeItems.filter {
                if case .needsAttention = $0.phase { return true }
                return false
            }
            let detail = failedCount == 1
                ? (matching.first?.filename ?? AppStrings.ios_app_importtileitemscount(1))
                : AppStrings.ios_app_importtileitemscount(failedCount)
            return .needsAttention(detail: detail)
        }
        let queuedOrActiveTotal = max(pendingCount, inFlightCount)
        let localReadyItems = activeItems.filter {
            if case .readyToReview = $0.phase { return true }
            return false
        }
        let effectiveRemoteCount = (readyToReviewCount > 0 && localReadyItems.isEmpty)
            ? max(0, remoteOnlyStagedReviews.count - readyToReviewCount)
            : remoteOnlyStagedReviews.count
        let liveReviewTotal = readyToReviewCount + effectiveRemoteCount
        if liveReviewTotal > 0 {
            let detail: String
            if liveReviewTotal == 1 {
                if let localName = localReadyItems.first?.filename {
                    detail = localName
                } else if let remoteTitle = remoteOnlyStagedReviews.first?.preferredTitle {
                    detail = remoteTitle
                } else {
                    detail = AppStrings.ios_app_importtilereadycount(1)
                }
            } else {
                detail = AppStrings.ios_app_importtilereadycount(liveReviewTotal)
            }
            return .readyToReview(detail: detail)
        }

        let otherQueuedCount = max(0, queuedOrActiveTotal - 1)
        if let checkingItem = activeItems.first(where: {
            if case .sending = $0.phase, $0.resumableProgress?.phase == .checking { return true }
            return false
        }), let progress = checkingItem.resumableProgress {
            return .checking(detail: Self.resumableProgressDetail(progress: progress, otherQueuedCount: otherQueuedCount))
        }
        if let sendingResumable = activeItems.first(where: {
            if case .sending = $0.phase, $0.resumableProgress?.phase == .sending { return true }
            return false
        }), let progress = sendingResumable.resumableProgress {
            return .sending(detail: Self.resumableProgressDetail(progress: progress, otherQueuedCount: otherQueuedCount))
        }

        let pausedInFlightCount = activeItems.filter {
            if case .sending = $0.phase, $0.resumableProgress?.phase == .paused { return true }
            return false
        }.count
        let activeNonPausedInFlight = max(0, inFlightCount - pausedInFlightCount)
        if activeNonPausedInFlight > 0 {
            let matching = activeItems.filter {
                if case .sending = $0.phase { return $0.resumableProgress?.phase != .paused }
                return false
            }
            let detail = activeNonPausedInFlight == 1
                ? (matching.first?.filename ?? AppStrings.ios_app_importtilefilescount(1))
                : AppStrings.ios_app_importtilefilescount(activeNonPausedInFlight)
            return .sending(detail: detail)
        }

        let pausedResumable = activeItems.filter { item in
            switch item.phase {
            case .sending:
                return item.resumableProgress?.phase == .paused
            case .waiting:
                return item.resumableProgress != nil
            case .readyToReview, .reviewExpired, .needsAttention:
                return false
            }
        }.max { lhs, rhs in
            let lBytes = lhs.resumableProgress?.bytesSent ?? 0
            let rBytes = rhs.resumableProgress?.bytesSent ?? 0
            if lBytes != rBytes { return lBytes < rBytes }
            return lhs.createdAt < rhs.createdAt
        }
        if let pausedResumable, let progress = pausedResumable.resumableProgress {
            return .paused(detail: Self.resumableProgressDetail(progress: progress, otherQueuedCount: otherQueuedCount))
        }

        if pendingCount > 0 {
            let detail = isOfflineOrUnpaired
                ? AppStrings.ios_app_importtilewaitingforjournal()
                : AppStrings.ios_app_importtilewaitingcount(pendingCount)
            return .waiting(detail: detail)
        }
        if remoteActiveUploadsCount > 0 {
            return .sending(detail: AppStrings.ios_app_importtilefilescount(remoteActiveUploadsCount))
        }
        if reviewExpiredCount > 0 {
            let expiredItems = activeItems.filter {
                if case .reviewExpired = $0.phase { return true }
                return false
            }
            let detail = reviewExpiredCount == 1
                ? (expiredItems.first?.filename ?? AppStrings.ios_app_importtileitemscount(1))
                : AppStrings.ios_app_importtileitemscount(reviewExpiredCount)
            return .reviewExpired(detail: detail)
        }
        return .idle
    }
}

/// Distinct shape + color marker for each active import tile state (never color alone).
struct HomeImportStateMarker: View {
    let signal: HomeImportTileSignal
    @ScaledMetric(relativeTo: .caption) private var size: CGFloat = 10

    var body: some View {
        self.shape
            .frame(width: self.size, height: self.size)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var shape: some View {
        switch self.signal {
        case .idle:
            EmptyView()
        case .waiting, .reviewExpired:
            Circle().strokeBorder(.secondary, lineWidth: 1.5)
        case .paused:
            HStack(spacing: max(1.5, self.size * 0.2)) {
                Capsule().fill(.secondary).frame(width: max(2, self.size * 0.26), height: self.size * 0.85)
                Capsule().fill(.secondary).frame(width: max(2, self.size * 0.26), height: self.size * 0.85)
            }
        case .sending:
            Circle().fill(Color.solOrange)
        case .checking:
            Circle().strokeBorder(Color.solOrange, lineWidth: 1.75)
        case .readyToReview:
            ZStack {
                Circle().strokeBorder(Color.solOrange, lineWidth: 1.5)
                Circle()
                    .fill(Color.solOrange)
                    .frame(width: self.size * 0.42, height: self.size * 0.42)
            }
        case .needsAttention:
            ZStack {
                Circle().strokeBorder(Color.attentionInk, lineWidth: 1.5)
                Capsule()
                    .fill(Color.attentionInk)
                    .frame(width: self.size * 0.7, height: 1.5)
            }
        }
    }
}

struct HomeImportTile: View {
    @Environment(ShellNavModel.self) private var nav
    @Environment(ShareTransferHolder.self) private var shareTransferHolder: ShareTransferHolder?
    @Environment(AppConfig.self) private var appConfig: AppConfig?
    @Environment(TunnelManager.self) private var tunnelManager: TunnelManager?
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen: PendingJournalOpenState?
    @ScaledMetric(relativeTo: .headline) private var glyphSize: CGFloat = 20

    private var canOpenJournal: Bool {
        (self.appConfig?.isPaired ?? false) && (self.appConfig?.journalSendConfirmed ?? false)
    }

    private var summary: HomeImportSummary {
        HomeImportSummary.build(
            localReadyToReviewCount: self.shareTransferHolder?.readyToReviewCount ?? 0,
            localReviewExpiredCount: self.shareTransferHolder?.reviewExpiredCount ?? 0,
            localActiveItems: self.shareTransferHolder?.liveActiveItems ?? [],
            catalogWaiting: self.appConfig?.sourcesCatalog.catalog?.waiting,
            canUseCatalog: self.canOpenJournal
        )
    }

    private var signal: HomeImportTileSignal {
        let holder = self.shareTransferHolder
        let summary = self.summary
        let isOfflineOrUnpaired = !(self.appConfig?.isPaired ?? false)
            || !(self.tunnelManager?.state.isConnected ?? false)
            || (self.appConfig?.awaitingMarkConfirmation ?? false)
            || (holder?.isPairingRefused ?? false)
        return HomeImportTileSignal.resolve(
            failedCount: holder?.failedCount ?? 0,
            readyToReviewCount: holder?.readyToReviewCount ?? 0,
            reviewExpiredCount: holder?.reviewExpiredCount ?? 0,
            inFlightCount: holder?.inFlightCount ?? 0,
            pendingCount: holder?.pendingCount ?? 0,
            activeItems: holder?.liveActiveItems ?? [],
            isOfflineOrUnpaired: isOfflineOrUnpaired,
            remoteOnlyStagedReviews: summary.remoteOnlyStagedReviews,
            remoteActiveUploadsCount: summary.remoteActiveUploadsCount
        )
    }

    private func handleTap() {
        let holder = self.shareTransferHolder
        let action = HomeImportTileTapAction.resolve(
            canOpenJournal: self.canOpenJournal,
            isPairingRefused: holder?.isPairingRefused ?? false,
            localFailedCount: holder?.failedCount ?? 0,
            localInFlightCount: holder?.inFlightCount ?? 0,
            localPendingCount: holder?.pendingCount ?? 0,
            localReviewExpiredCount: holder?.reviewExpiredCount ?? 0,
            summary: self.summary
        )
        switch action {
        case .openImportPane:
            self.nav.selectFromDeck(ShellDestination.import)
        case .openJournalReview(let path):
            if let pendingJournalOpen = self.pendingJournalOpen {
                pendingJournalOpen.open(path: path)
            } else {
                self.nav.selectFromDeck(ShellDestination.import)
            }
        }
    }

    var body: some View {
        let resolved = self.signal
        if resolved == .idle {
            HomeDestinationTile(
                glyph: "square.and.arrow.down",
                title: SourceVocabulary.importTitle,
                subline: SourceVocabulary.importSubline,
                badgeVisible: false,
                identifier: "dayHome.importEntry",
                action: { self.handleTap() }
            )
        } else {
            self.activeTile(resolved)
        }
    }

    private func activeTile(_ resolved: HomeImportTileSignal) -> some View {
        let isAttention: Bool = if case .needsAttention = resolved { true } else { false }
        return Button {
            self.handleTap()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: self.glyphSize, weight: .medium))
                    .foregroundStyle(self.glyphTint(for: resolved))
                    .frame(minHeight: ShellMetrics.tileTopLineHeight, alignment: .top)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HomeTileText(SourceVocabulary.importTitle, role: .name)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let statusWord = resolved.statusWord {
                        HomeTileStateRow(word: statusWord, color: self.wordColor(for: resolved), lines: 2) {
                            HomeImportStateMarker(signal: resolved)
                        }
                    }
                    HomeTileText(resolved.detailText, role: .line)
                        .foregroundStyle(isAttention ? AnyShapeStyle(Color.inkSoft) : AnyShapeStyle(.secondary))
                        .tileLineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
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
        .background(isAttention ? Color.attentionSurface : Color.deckSurface, in: ShellMetrics.tileShape)
        .overlay {
            ShellMetrics.tileShape.stroke(self.borderColor(for: resolved), lineWidth: self.borderWidth(for: resolved))
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(resolved.accessibilityLabel)
        .accessibilityValue(resolved.accessibilityValue)
        .accessibilityIdentifier("dayHome.importEntry")
        .hoverEffect(.highlight)
    }

    private func glyphTint(for signal: HomeImportTileSignal) -> Color {
        switch signal {
        case .needsAttention: .attentionInk
        case .readyToReview, .sending, .checking: Color.solOrangeAdaptive
        case .waiting, .paused, .reviewExpired, .idle: .secondary
        }
    }

    private func wordColor(for signal: HomeImportTileSignal) -> Color {
        switch signal {
        case .needsAttention: .attentionInk
        case .readyToReview, .sending, .checking: Color.solOrangeAdaptive
        case .waiting, .paused, .reviewExpired, .idle: .secondary
        }
    }

    private func borderColor(for signal: HomeImportTileSignal) -> Color {
        switch signal {
        case .readyToReview: Color.solOrange.opacity(0.6)
        case .needsAttention: Color.attentionBorder
        case .idle, .waiting, .paused, .sending, .checking, .reviewExpired: Color.deckHairline
        }
    }

    private func borderWidth(for signal: HomeImportTileSignal) -> CGFloat {
        switch signal {
        case .needsAttention: 1.25
        case .readyToReview: 1
        case .idle, .waiting, .paused, .sending, .checking, .reviewExpired: 0.5
        }
    }
}
