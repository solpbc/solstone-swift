// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstonePhotosCore
import SwiftUI
import UIKit

/// The `so far` · `last taken in` rows. Three columns while every word fits its column: the name
/// column is as wide as the widest source name, so a name never breaks inside the word, and the
/// two facts share the rest. Above the default text size a fact's own word (`screenshots`) no
/// longer fits beside it, so the same phrases sit on the row itself.
nonisolated enum StatusPaneIntakeColumns {
    static func widestName(_ names: [String]) -> String {
        names.max { $0.count < $1.count } ?? ""
    }

    static func stacks(_ size: DynamicTypeSize) -> Bool {
        size > .large
    }
}

nonisolated enum StatusPaneWaitingSource: Equatable, Sendable {
    case audio, location, screencast, watch, calendar, obsidian, screenshots, photos, folders, safari, `import`

    var route: SourceRoute? {
        switch self {
        case .audio: .audio
        case .location: .location
        case .screencast: .screencast
        case .watch: .watch
        case .calendar: .calendar
        case .obsidian: .obsidian
        case .screenshots: .screenshots
        case .photos: .photos
        case .folders: .folders
        case .safari: .safari
        case .import: nil
        }
    }

    var kind: SourceKind? {
        switch self {
        case .audio: .observer
        case .location: .location
        case .screencast: .screencast
        case .watch: .watch
        case .calendar: .calendar
        case .obsidian: .obsidian
        case .screenshots: .screenshots
        case .photos: .photos
        case .folders: .folders
        case .safari: .safari
        case .import: nil
        }
    }

    var name: String {
        switch self {
        case .audio: AppStrings.ios_app_audio()
        case .location: AppStrings.ios_location_sourcedisplayname()
        case .screencast: SourceVocabulary.screencastDisplayName
        case .watch: AppStrings.ios_app_watchsourcedisplayname()
        case .calendar: CalendarVocabulary.label
        case .obsidian: ObsidianVocabulary.TITLE
        case .screenshots: ScreenshotsVocabulary.label
        case .photos: PhotosVocabulary.label
        case .folders: FoldersVocabulary.label
        case .safari: SafariVocabulary.label
        case .import: SourceVocabulary.importTitle
        }
    }
}

nonisolated struct StatusPaneWaitingRow: Equatable, Sendable {
    let source: StatusPaneWaitingSource
    let count: Int

    var route: SourceRoute? { self.source.route }
    var kind: SourceKind? { self.source.kind }
    var name: String { self.source.name }
    var id: String { self.route?.id ?? "import" }
    var destination: ShellDestination { self.route.map { .source($0) } ?? .import }
    var glyph: String { self.kind?.glyph ?? "square.and.arrow.down" }
}

nonisolated struct StatusPaneWaitingPresentation: Equatable, Sendable {
    let total: Int
    let rows: [StatusPaneWaitingRow]

    static func build(
        mobileAggregateCount: Int,
        audioCount: Int,
        locationCount: Int,
        screencastCount: Int,
        watchCount: Int,
        calendarCount: Int = 0,
        obsidianCount: Int = 0,
        screenshotsCount: Int = 0,
        photosCount: Int = 0,
        foldersCount: Int = 0,
        safariCount: Int = 0,
        glowCount: Int = 0,
        importCount: Int = 0
    ) -> Self {
        let candidates = [
            StatusPaneWaitingRow(source: .audio, count: audioCount),
            StatusPaneWaitingRow(source: .location, count: locationCount),
            StatusPaneWaitingRow(source: .screencast, count: screencastCount),
            StatusPaneWaitingRow(source: .watch, count: watchCount),
            StatusPaneWaitingRow(source: .calendar, count: calendarCount),
            StatusPaneWaitingRow(source: .obsidian, count: obsidianCount),
            StatusPaneWaitingRow(source: .screenshots, count: screenshotsCount),
            StatusPaneWaitingRow(source: .photos, count: photosCount),
            StatusPaneWaitingRow(source: .folders, count: foldersCount),
            StatusPaneWaitingRow(source: .safari, count: safariCount),
            StatusPaneWaitingRow(source: .import, count: importCount),
        ]
        return Self(
            total: mobileAggregateCount + watchCount + calendarCount + obsidianCount + screenshotsCount + photosCount + foldersCount + safariCount + glowCount + importCount,
            rows: candidates.filter { $0.count > 0 }
        )
    }
}

nonisolated enum StatusPaneStallTryAgain: Equatable, Sendable {
    case hidden
    case trying
    case ready

    nonisolated static func resolve(_ state: TunnelState) -> StatusPaneStallTryAgain {
        switch state {
        case .connecting, .connected:
            .trying
        case .disconnected:
            .ready
        case .error(let error):
            error.isRetryable ? .ready : .hidden
        }
    }

    func perform(_ action: () -> Void) {
        if case .ready = self { action() }
    }
}

nonisolated enum StatusPaneStallJournalRow: Equatable, Sendable {
    case reason
    case tryAgain(StatusPaneStallTryAgain)
    case pairAgain
    case addresses

    var accessibilityIdentifier: String {
        switch self {
        case .reason: "shell.pane.status.stall.reason"
        case .tryAgain: "shell.pane.status.stall.tryAgain"
        case .pairAgain: "shell.pane.status.stall.pairAgain"
        case .addresses: "shell.pane.status.addressesTried"
        }
    }
}

nonisolated enum StatusPaneStallJournal {
    static func rows(
        tryAgain: StatusPaneStallTryAgain,
        hasDisplayableLastHeard: Bool,
        hasTriedAddresses: Bool
    ) -> [StatusPaneStallJournalRow] {
        var rows: [StatusPaneStallJournalRow] = []
        if hasDisplayableLastHeard { rows.append(.reason) }
        if case .hidden = tryAgain {} else { rows.append(.tryAgain(tryAgain)) }
        rows.append(.pairAgain)
        if hasTriedAddresses { rows.append(.addresses) }
        return rows
    }
}

nonisolated struct StatusPaneLead: Equatable, Sendable {
    enum Lead: Equatable, Sendable {
        case count(count: Int, caption: String?, statusLine: String)
        case headline(String)
    }

    enum Region: Equatable, Sendable {
        case status(title: String, identifier: String, accessibilityValue: String)
        case stalled
        case confirmMark(title: String, identifier: String)
        case pairAgain

        var accessibilityIdentifier: String {
            switch self {
            case .status(_, let identifier, _):
                identifier
            case .stalled:
                "shell.pane.status.degraded"
            case .confirmMark(_, let identifier):
                identifier
            case .pairAgain:
                "shell.pane.status.pairAgain"
            }
        }

        /// The state waits on one thing only the owner can do.
        var isOwnerAction: Bool {
            switch self {
            case .confirmMark, .pairAgain: true
            case .status, .stalled: false
            }
        }
    }

    var lead: Lead
    let subline: String?
    let region: Region
    let showsStandingSyncFootnote: Bool
    /// The gap notice beside a lead that is about something else (held, offline,
    /// sending, no journal). When the notice is itself the lead, this is false.
    var showsJournalGapNotice = false
    var journalGapDayLine: String? = nil

    var buttonTitle: String? {
        switch self.region {
        case .confirmMark(let title, _): title
        default: nil
        }
    }

    var headline: String {
        switch self.lead {
        case .headline(let text): text
        case .count(_, _, let statusLine): statusLine
        }
    }

    static func resolve(
        pillState: HomeStatusPillState,
        waitingTotal: Int,
        showsConnectionDetails: Bool,
        gapDayLine: String? = nil,
        waitingIsKnown: Bool = true,
        hasPendingFolderFiles: Bool = false
    ) -> StatusPaneLead {
        var resolved = Self.resolveLead(
            pillState: pillState,
            waitingTotal: waitingTotal,
            showsConnectionDetails: showsConnectionDetails,
            gapDayLine: gapDayLine
        )
        if hasPendingFolderFiles && waitingTotal == 0 && pillState == .caughtUp {
            resolved.lead = .headline(SourceVocabulary.connectedLabel)
        }
        if !waitingIsKnown {
            if case .count(_, _, let statusLine) = resolved.lead {
                resolved.lead = .headline(statusLine)
            }
            if pillState == .caughtUp || pillState == .syncing || pillState == .waiting {
                resolved.lead = .headline(waitingTotal > 0 ? SourceVocabulary.waitingToSync : SourceVocabulary.connectedLabel)
            }
        }
        resolved.showsJournalGapNotice = gapDayLine != nil && pillState != .journalGap
        resolved.journalGapDayLine = gapDayLine
        return resolved
    }

    private static func resolveLead(
        pillState: HomeStatusPillState,
        waitingTotal: Int,
        showsConnectionDetails: Bool,
        gapDayLine: String? = nil
    ) -> StatusPaneLead {
        if pillState == .journalGap {
            // The journal is reachable and nothing is waiting, so the connection row stays
            // `connected`; the lead says what did not arrive.
            return StatusPaneLead(
                lead: .headline(SourceVocabulary.journalGapHeadline),
                subline: gapDayLine ?? SourceVocabulary.journalGapUndated,
                region: .status(
                    title: SourceVocabulary.connectedLabel,
                    identifier: "shell.pane.status.connected",
                    accessibilityValue: SourceVocabulary.connectedLabel
                ),
                showsStandingSyncFootnote: showsConnectionDetails,
                journalGapDayLine: gapDayLine
            )
        }
        if case .importsReadyToReview(let count) = pillState, waitingTotal == 0 {
            return StatusPaneLead(
                lead: .headline(AppStrings.ios_app_importstatusleadready(count)),
                subline: AppStrings.ios_app_importstatusleadreadysubline(),
                region: .status(
                    title: SourceVocabulary.connectedLabel,
                    identifier: "shell.pane.status.connected",
                    accessibilityValue: SourceVocabulary.connectedLabel
                ),
                showsStandingSyncFootnote: showsConnectionDetails
            )
        }
        if pillState == .importsNeedAttention, waitingTotal == 0 {
            return StatusPaneLead(
                lead: .headline(AppStrings.ios_app_importstatusleadattention()),
                subline: AppStrings.ios_app_importstatusleadattentionsubline(),
                region: .status(
                    title: SourceVocabulary.connectedLabel,
                    identifier: "shell.pane.status.connected",
                    accessibilityValue: SourceVocabulary.connectedLabel
                ),
                showsStandingSyncFootnote: showsConnectionDetails
            )
        }
        if pillState == .awaitingMarkConfirmation {
            let lead: Lead = waitingTotal > 0
                ? .count(
                    count: waitingTotal,
                    caption: SourceVocabulary.waitingToSync,
                    statusLine: SourceVocabulary.awaitingMarkConfirmationLine
                )
                : .headline(SourceVocabulary.awaitingMarkConfirmationLine)
            return StatusPaneLead(
                lead: lead,
                subline: SourceVocabulary.awaitingMarkConfirmationSubline,
                region: .confirmMark(
                    title: SourceVocabulary.confirmTheMarkAction,
                    identifier: "shell.pane.status.awaitingMarkConfirmation"
                ),
                showsStandingSyncFootnote: false
            )
        }

        if pillState == .refused {
            return StatusPaneLead(
                lead: waitingTotal > 0
                    ? .count(
                        count: waitingTotal,
                        caption: SourceVocabulary.waitingToSync,
                        statusLine: SourceVocabulary.rePairLine
                    )
                    : .headline(SourceVocabulary.rePairLine),
                subline: SourceVocabulary.rePairSubline,
                region: .pairAgain,
                showsStandingSyncFootnote: false
            )
        }

        let showsStandingSyncFootnote = showsConnectionDetails && pillState != .stalled
        let subline: String? = nil
        let region: Region
        if pillState == .stalled {
            region = .stalled
        } else {
            let identifier = (pillState == .caughtUp || pillState == .syncing || pillState == .waiting || pillState == .importsNeedAttention || {
                if case .importsReadyToReview = pillState { return true }
                return false
            }())
                ? "shell.pane.status.connected"
                : "shell.pane.status.degraded"
            let regionTitle = pillState == .waiting ? SourceVocabulary.connectedLabel : pillState.label
            region = .status(
                title: regionTitle,
                identifier: identifier,
                accessibilityValue: regionTitle
            )
        }

        let lead: Lead
        if waitingTotal > 0 {
            let statusLine: String = switch pillState {
            case .syncing: SourceVocabulary.syncingToYourJournal
            case .waiting, .caughtUp, .journalGap, .importsReadyToReview, .importsNeedAttention: SourceVocabulary.connectedLabel
            case .connecting: SourceVocabulary.statusConnectingLabel
            case .offline: SourceVocabulary.heldOnThisDevice
            case .notPaired: SourceVocabulary.dayLocalityNoJournal
            case .stalled: SourceVocabulary.stallCantReachYourJournal
            case .refused: SourceVocabulary.rePairLine
            case .awaitingMarkConfirmation: SourceVocabulary.awaitingMarkConfirmationLine
            }
            let caption: String? = pillState == .syncing ? nil : SourceVocabulary.waitingToSync
            lead = .count(
                count: waitingTotal,
                caption: caption,
                statusLine: statusLine
            )
        } else {
            let headline: String = switch pillState {
            case .notPaired: SourceVocabulary.dayLocalityNoJournal
            case .offline: SourceVocabulary.heldOnThisDevice
            case .connecting: SourceVocabulary.statusConnectingLabel
            case .caughtUp: SourceVocabulary.syncedHeadline
            case .syncing: SourceVocabulary.syncingToYourJournal
            case .waiting: SourceVocabulary.waitingToSync
            case .importsReadyToReview(let count): AppStrings.ios_app_importstatusleadready(count)
            case .importsNeedAttention: AppStrings.ios_app_importstatusleadattention()
            case .journalGap: SourceVocabulary.journalGapHeadline
            case .stalled: SourceVocabulary.stallCantReachYourJournal
            case .refused: SourceVocabulary.rePairLine
            case .awaitingMarkConfirmation: SourceVocabulary.awaitingMarkConfirmationLine
            }
            lead = .headline(headline)
        }

        return StatusPaneLead(
            lead: lead,
            subline: subline,
            region: region,
            showsStandingSyncFootnote: showsStandingSyncFootnote
        )
    }
}

struct StatusPane: View {
    let presentation: ShellPanePresentation
    var journalMark: JournalMark? = nil

    @Environment(AppConfig.self) private var appConfig
    @Environment(ShellStatusContext.self) private var shellStatusContext
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(ConnectionStallMonitor.self) private var connectionStallMonitor
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @Environment(DiagnosticLog.self) private var diagnosticLog
    @Environment(ProblemReportsManager.self) private var problemReportsManager
    @Environment(MobileSegmentTransferHolder.self) private var mobileSegmentTransferHolder
    @Environment(JournalGapVisit.self) private var journalGapVisit
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder
    @Environment(GarminWatchManager.self) private var garminWatchManager: GarminWatchManager?
    @Environment(CalendarTransferHolder.self) private var calendarTransferHolder: CalendarTransferHolder?
    @Environment(ObsidianTransferHolder.self) private var obsidianTransferHolder: ObsidianTransferHolder?
    @Environment(ScreenshotsSourceEngine.self) private var screenshotsSource: ScreenshotsSourceEngine?
    #if SOLSTONE_PHOTOS_LIBRARY
    @Environment(PhotosLibraryEngine.self) private var photosSource: PhotosLibraryEngine?
    #endif
    @Environment(FoldersSourceHandle.self) private var foldersSourceHandle: FoldersSourceHandle?
    @Environment(ShareTransferHolder.self) private var shareTransferHolder
    @Environment(SafariSourceModel.self) private var safariSource: SafariSourceModel?
    @Environment(SourceIntakeModel.self) private var sourceIntake: SourceIntakeModel?
    @Environment(FinishSyncingCoordinator.self) private var finishSyncingCoordinator: FinishSyncingCoordinator?
    @Environment(LocationManager.self) private var locationManager: LocationManager?
    @Environment(ObserverManager.self) private var observerManager: ObserverManager?
    @Environment(ExportBackgroundDownloadCoordinator.self) private var exportBackgroundDownloadCoordinator: ExportBackgroundDownloadCoordinator?
    @Environment(TransferStatusMirror.self) private var transferStatusMirror: TransferStatusMirror?
    @WatchPipelineInputReader private var watchPipelineInputs
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isOnRightSide) private var isOnRightSide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PairFlowRouter.self) private var pairFlowRouter
    @Environment(JournalSendRelease.self) private var journalSendRelease
    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var headingFocused: Bool
    @ScaledMetric(relativeTo: .largeTitle) private var heroCountSize: CGFloat = 44
    @State private var justCopiedSnapshot = false
    @State private var snapshotCopyTask: Task<Void, Never>?
    @State private var isProbing = false
    @State private var probeCheckedAt: Date?
    @State private var probeAlive = false
    @State private var probeMilliseconds = 0
    @State private var transferRate: Double = 0

    private var headingString: String { SourceVocabulary.statusTitle }

    /// The address the connection actually won through, else the first paired address.
    private var serverHost: String {
        self.tunnelManager.connectedDirectAddress ?? self.appConfig.host
    }

    /// Shown while not connected: the direct addresses the last dial tried, and how each went.
    private var triedAddresses: TriedAddresses? {
        guard self.appConfig.isPaired, let tried = self.tunnelManager.lastFailedDial else { return nil }
        switch self.tunnelManager.state {
        case .error:
            return tried
        case .connected, .connecting, .disconnected:
            return nil
        }
    }

    private var yourJournalIdentity: JournalIdentity {
        JournalIdentity.select(
            isPaired: self.appConfig.isPaired,
            sendConfirmed: self.appConfig.journalSendConfirmed,
            mark: self.journalMark
        )
    }

    private var showsConnectionDetails: Bool {
        self.appConfig.isPaired && self.tunnelManager.state.isConnected
    }

    private var probeDisplay: String? {
        guard let checkedAt = self.probeCheckedAt else { return nil }
        let secondsAgo = Date().timeIntervalSince(checkedAt)
        return SourceVocabulary.probeChecked(
            alive: self.probeAlive,
            milliseconds: self.probeMilliseconds,
            relative: SourceVocabulary.probeRelativeLabel(secondsAgo: secondsAgo)
        )
    }

    private var probeDisplayColor: Color {
        self.probeAlive ? .green : .orange
    }

    /// Lines captured for this visit. The pill follows the live reader; this pane keeps these.
    private var displayedJournalGap: JournalGapNotice {
        self.journalGapVisit.displayedNotice(
            live: self.mobileSegmentTransferHolder.journalGapNotice.losses,
            now: Date()
        )
    }

    private var leadModel: StatusPaneLead {
        StatusPaneLead.resolve(
            pillState: self.pillState,
            waitingTotal: self.waitingTotal,
            showsConnectionDetails: self.showsConnectionDetails,
            gapDayLine: self.displayedJournalGap.dayLine,
            waitingIsKnown: self.safariSource?.waitingIsKnown != false,
            hasPendingFolderFiles: (self.foldersSourceHandle?.source.waitingCount ?? 0) > 0
        )
    }

    private func confirmMarkTapped() {
        let decision = AwaitingMarkConfirmationPrompt.decide(
            retrySettled: self.appConfig.retrySettleIfNeeded(),
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation
        )
        if decision.kickConfirmedSend {
            self.journalSendRelease.kickConfirmedSend()
        }
        guard decision.present else { return }
        if self.presentation.isPhoneModal {
            self.dismiss()
            Task { @MainActor in
                self.pairFlowRouter.present(.confirmHeldJournal)
            }
        } else {
            self.pairFlowRouter.present(.confirmHeldJournal)
        }
    }

    /// What the status view leads with, per the shell contract: the count, then what
    /// is happening to it. The pane had been opening straight into `your journal` and
    /// its connection facts — the one number an owner opens this view to read was not
    /// on it at all.
    ///
    /// ⛔ Caught up is stated in words. A zero is not the same claim as "all caught
    /// up", and rendering `0` where a count goes invites reading it as a failure.
    @ViewBuilder
    private var leadSection: some View {
        Section {
            if !self.appConfig.isPaired && self.waitingTotal > 0 {
                NavigationLink(value: ShellDestination.onThisDevice) {
                    Text(LocalWaiting.title(self.waitingTotal, known: self.safariSource?.waitingIsKnown != false))
                        .font(.headline)
                }
                .accessibilityIdentifier("status.localWaiting")
            } else {
                self.connectionLead
            }

            if self.leadModel.showsJournalGapNotice {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SourceVocabulary.journalGapHeadline)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(self.leadModel.journalGapDayLine ?? SourceVocabulary.journalGapUndated)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("shell.pane.status.journalGap")
            }
        }
    }

    private var connectionLead: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch self.leadModel.lead {
            case .count(let count, let caption, let statusLine):
                Text("\(count)")
                    .font(.system(size: self.heroCountSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                if let caption {
                    Text(caption)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    HomeStatusDot(state: self.pillState)
                    Text(statusLine)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(self.leadStatusColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, caption == nil ? 4 : 8)
            case .headline(let headline):
                HStack(spacing: 8) {
                    HomeStatusDot(state: self.pillState)
                    Text(headline)
                        .font(ShellFont.display(26, relativeTo: .title))
                        .foregroundStyle(.primary)
                }
            }
            if let subline = self.leadModel.subline {
                Text(subline)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("shell.pane.status.lead")
    }

    /// Every waiting row opens that source, so the breakdown is a way in rather than
    /// a dead end. Only sources holding queued sealed items appear, and a multi-source
    /// segment is listed under its primary origin source alone (screen > audio > location).
    /// A row carries no number: the lead count is the only number on the shell.
    @ViewBuilder
    private var whatIsWaitingSection: some View {
        let nonImportRows = self.waitingRows.filter { $0.source != .import }
        let importSubline = self.importStatusRowSubline
        let glow = self.appConfig.glowSession
        if !nonImportRows.isEmpty || importSubline != nil || (glow?.pendingCount ?? 0) > 0 {
            Section {
                ForEach(nonImportRows, id: \.id) { row in
                    NavigationLink(value: row.destination) {
                        HStack(spacing: 14) {
                            Image(systemName: row.glyph)
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(Color.solOrangeAdaptive)
                                .frame(width: 26)
                                .accessibilityHidden(true)
                            Text(row.name)
                                .font(ShellFont.tileName)
                            Spacer(minLength: 8)
                        }
                        .frame(minHeight: 44)
                        .accessibilityLabel(row.name)
                        .accessibilityValue(SourceVocabulary.waitingToSync)
                    }
                    .accessibilityIdentifier("shell.pane.status.waiting.\(row.id)")
                    .hoverEffect(.highlight)
                }
                if let glow, glow.pendingCount > 0 {
                    NavigationLink {
                        GlowSettings()
                    } label: {
                        Text(AppStrings.ios_glow_settings_title())
                            .font(ShellFont.tileName)
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("shell.pane.status.waiting.glow")
                }
                if let importSubline {
                    NavigationLink(value: ShellDestination.import) {
                        HStack(spacing: 14) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(Color.solOrangeAdaptive)
                                .frame(width: 26)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(SourceVocabulary.importTitle)
                                    .font(ShellFont.tileName)
                                Text(importSubline)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                        }
                        .frame(minHeight: 44)
                        .accessibilityLabel(SourceVocabulary.importTitle)
                        .accessibilityValue(importSubline)
                    }
                    .accessibilityIdentifier("shell.pane.status.waiting.import")
                    .hoverEffect(.highlight)
                }
            } header: {
                Text(SourceVocabulary.whatIsWaitingSection)
                    .foregroundStyle(Color(uiColor: .label))
            }
        }
    }

    nonisolated static func resolveImportStatusRowSubline(
        failedCount: Int,
        isPairingRefused: Bool,
        pendingCount: Int,
        liveReadyToReviewCount: Int,
        reviewExpiredCount: Int,
        resumablePhases: [TransferResumablePhase],
        inFlightCount: Int
    ) -> String? {
        if failedCount > 0 || (isPairingRefused && pendingCount > 0) {
            return AppStrings.ios_app_importstatusleadattention()
        }
        if liveReadyToReviewCount > 0 {
            return AppStrings.ios_app_importstatuspillready(liveReadyToReviewCount)
        }
        if resumablePhases.contains(.checking) {
            return AppStrings.ios_app_importtilechecking()
        }
        if resumablePhases.contains(.sending) {
            return AppStrings.ios_app_importsendingdetail()
        }
        if !resumablePhases.isEmpty {
            return AppStrings.ios_app_importtilepaused()
        }
        if inFlightCount > 0 {
            return AppStrings.ios_app_importsendingdetail()
        }
        if pendingCount > 0 {
            return AppStrings.ios_app_importwaitingdetail()
        }
        if reviewExpiredCount > 0 {
            return AppStrings.ios_app_importexpired()
        }
        return nil
    }

    private var importStatusRowSubline: String? {
        Self.resolveImportStatusRowSubline(
            failedCount: self.shareTransferHolder.failedCount,
            isPairingRefused: self.shareTransferHolder.isPairingRefused,
            pendingCount: self.shareTransferHolder.pendingCount,
            liveReadyToReviewCount: self.importSummary.liveReadyToReviewCount,
            reviewExpiredCount: self.shareTransferHolder.reviewExpiredCount,
            resumablePhases: self.shareTransferHolder.resumableProgressByItemID.values.map(\.phase),
            inFlightCount: self.shareTransferHolder.inFlightCount
        )
    }

    nonisolated static func visibleIntakeRows(
        _ rows: [SourceIntakeStatusRow],
        isPaired: Bool
    ) -> [SourceIntakeStatusRow] {
        guard !isPaired else { return rows }
        return rows.filter { $0.last != nil }
    }

    @ViewBuilder
    private var intakeSection: some View {
        if let model = self.sourceIntake,
           let allRows = model.statusRows(
               includeSafari: SafariSourceModel.isBundled,
               includeWatch: watchSourceModel(
                   from: self.watchPipelineInputs.lane(now: model.now),
                   isJournalPaired: self.appConfig.isPaired
               ) != nil || (self.garminWatchManager?.isActivated == true),
               locale: .current,
               calendar: .current
           ) {
            let rows = Self.visibleIntakeRows(allRows, isPaired: self.appConfig.isPaired)
            if !rows.isEmpty {
                let widest = StatusPaneIntakeColumns.widestName(rows.map(\.name))
                Section {
                    ForEach(rows) { row in
                        NavigationLink(value: row.destination) {
                            self.intakeRow(row, widest: widest)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(row.name)
                                .accessibilityValue(row.last.map { AppStrings.ios_frame_statuspane_n565("\(row.soFar)", "\($0)") } ?? row.soFar)
                        }
                        .accessibilityIdentifier("intake.status.\(row.id)")
                    }
                } header: {
                    // Beside Home, headings over nothing but `nothing yet` stay away.
                    if !self.stacksIntakeRows, !self.isOnRightSide || rows.contains(where: { $0.last != nil }) {
                        // The headings sit over the columns they name: the source names' width first,
                        // and the row's disclosure chevron's width last.
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(widest)
                                .font(ShellFont.tileName)
                                .fixedSize()
                                .hidden()
                            Text(SourceIntakePhrases.soFar)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(SourceIntakePhrases.lastTakenIn)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.trailing, Self.intakeChevronAllowance)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                    }
                }
            }
        }
    }

    /// The width a row's disclosure chevron takes beside its content.
    private static let intakeChevronAllowance: CGFloat = 20

    private var stacksIntakeRows: Bool {
        StatusPaneIntakeColumns.stacks(self.dynamicTypeSize)
    }

    @ViewBuilder
    private func intakeRow(_ row: SourceIntakeStatusRow, widest: String) -> some View {
        if self.stacksIntakeRows {
            VStack(alignment: .leading, spacing: 6) {
                Text(row.name)
                    .font(ShellFont.tileName)
                    .frame(maxWidth: .infinity, alignment: .leading)
                LabeledContent(SourceIntakePhrases.soFar, value: row.soFar)
                if let last = row.last {
                    LabeledContent(SourceIntakePhrases.lastTakenIn, value: last)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 44)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                ZStack(alignment: .leading) {
                    Text(widest).hidden()
                    Text(row.name)
                }
                .font(ShellFont.tileName)
                .fixedSize()
                Text(row.soFar)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // With nothing taken in yet, the so-far value spans the last-taken-in column too.
                if let last = row.last {
                    Text(last)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(minHeight: 44)
        }
    }

    private var importSummary: HomeImportSummary {
        HomeImportSummary.build(
            localReadyToReviewCount: self.shareTransferHolder.readyToReviewCount,
            localReviewExpiredCount: self.shareTransferHolder.reviewExpiredCount,
            localActiveItems: self.shareTransferHolder.liveActiveItems,
            catalogWaiting: self.appConfig.sourcesCatalog.catalog?.waiting,
            canUseCatalog: self.appConfig.isPaired && self.appConfig.journalSendConfirmed
        )
    }

    private var pillState: HomeStatusPillState {
        HomeStatusPillState.resolve(
            isPaired: self.appConfig.isPaired,
            status: self.connectionSyncModel.status,
            hasBacklog: self.waitingTotal > 0,
            syncingLingers: self.connectionSyncModel.syncingLingers,
            isStalled: self.connectionStallMonitor.isStalled,
            asksToPairAgain: self.tunnelManager.state.asksToPairAgain,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
            hasJournalGap: self.displayedJournalGap.isShowing,
            importReadyToReviewCount: self.importSummary.statusPillReviewCount,
            importNeedsAttentionCount: self.shareTransferHolder.failedCount
        )
    }

    /// Orange is reserved for material actually moving. A held or unpaired state is
    /// not a warning and does not get the accent.
    private var leadStatusColor: Color {
        if case .syncing = self.pillState { return .solOrangeAdaptive }
        return .secondary
    }

    private var waitingTotal: Int {
        self.waitingPresentation.total
    }

    private var waitingRows: [StatusPaneWaitingRow] {
        self.waitingPresentation.rows
    }

    private var waitingPresentation: StatusPaneWaitingPresentation {
        StatusPaneWaitingPresentation.build(
            mobileAggregateCount: self.mobileSegmentTransferHolder.pendingCount,
            audioCount: self.mobileSegmentTransferHolder.primaryPendingCount(for: .audio),
            locationCount: self.mobileSegmentTransferHolder.primaryPendingCount(for: .location),
            screencastCount: self.mobileSegmentTransferHolder.primaryPendingCount(for: .screencast),
            watchCount: self.watchUploaderHolder.pendingCount,
            calendarCount: self.calendarTransferHolder?.pendingCount ?? 0,
            obsidianCount: self.obsidianTransferHolder?.pendingCount ?? 0,
            screenshotsCount: self.screenshotsSource?.waitingCount ?? 0,
            photosCount: self.photosWaitingCount,
            foldersCount: self.foldersSourceHandle?.source.displayWaitingCount ?? 0,
            safariCount: self.safariSource?.waitingCount ?? 0,
            glowCount: self.appConfig.glowSession?.pendingCount ?? 0,
            // Import failures and ready-to-review items are never lumped into "waiting to sync".
            importCount: self.shareTransferHolder.pendingCount
        )
    }

    private var photosWaitingCount: Int {
        #if SOLSTONE_PHOTOS_LIBRARY
        return self.photosSource?.outboxWaitingCount ?? 0
        #else
        return 0
        #endif
    }

    @ViewBuilder
    var body: some View {
        if self.presentation.isPhoneModal {
            self.paneContent
                .accessibilityAddTraits(.isModal)
                .containerShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            self.paneContent
        }
    }

    @ViewBuilder
    private func renderTriedAddresses(_ tried: TriedAddresses) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(AppStrings.ios_home_rendertriedaddresses())
            ForEach(Array(tried.ownerLines.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("shell.pane.status.addressesTried")
    }

    @ViewBuilder
    private func renderStalledTryAgainButton(_ mode: StatusPaneStallTryAgain) -> some View {
        Button {
            mode.perform {
                Task {
                    await self.tunnelManager.retryNow()
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(mode == .trying ? SourceVocabulary.stallTryingLabel : SourceVocabulary.stallTryAgainLabel)
                    .font(.body)
                Text(SourceVocabulary.stallTriesEveryAddress)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(mode != .ready)
        // A list button takes the accent tint, which painted this row and its sub-line link
        // blue beside a pair-again row in the pane ink. Same ink for both remedies.
        .tint(.primary)
        .accessibilityIdentifier(StatusPaneStallJournalRow.tryAgain(mode).accessibilityIdentifier)
    }

    @ViewBuilder
    private var renderStalledPairAgainLink: some View {
        NavigationLink(value: ShellDestination.pairFlow) {
            VStack(alignment: .leading, spacing: 2) {
                Text(SourceVocabulary.stallPairAgainLabel)
                    .font(.body)
                Text(SourceVocabulary.stallPairAgainDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier(StatusPaneStallJournalRow.pairAgain.accessibilityIdentifier)
    }

    @ViewBuilder
    private func renderStalledRow(_ row: StatusPaneStallJournalRow, carriesDegraded: Bool) -> some View {
        if carriesDegraded {
            VStack(alignment: .leading, spacing: 4) {
                Text("")
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier(StatusPaneLead.Region.stalled.accessibilityIdentifier)
                switch row {
                case .reason:
                    if let heard = self.connectionStallMonitor.displayableLastHeardAt {
                        Text(SourceVocabulary.stallLastReached(date: heard, now: Date()))
                            .accessibilityIdentifier(row.accessibilityIdentifier)
                    }
                case .tryAgain(let mode):
                    self.renderStalledTryAgainButton(mode)
                case .pairAgain:
                    self.renderStalledPairAgainLink
                case .addresses:
                    if let tried = self.triedAddresses {
                        self.renderTriedAddresses(tried)
                    }
                }
            }
        } else {
            switch row {
            case .reason:
                if let heard = self.connectionStallMonitor.displayableLastHeardAt {
                    Text(SourceVocabulary.stallLastReached(date: heard, now: Date()))
                        .accessibilityIdentifier(row.accessibilityIdentifier)
                }
            case .tryAgain(let mode):
                self.renderStalledTryAgainButton(mode)
            case .pairAgain:
                self.renderStalledPairAgainLink
            case .addresses:
                if let tried = self.triedAddresses {
                    self.renderTriedAddresses(tried)
                }
            }
        }
    }

    private var backgroundSyncCardState: FinishSyncingCoordinator.CardState {
        guard let coordinator = self.finishSyncingCoordinator else { return .hidden }
        let totals = coordinator.liveSendableTotals()
        let sendableBytes = coordinator.liveSendableBytes()
        let isSustaining = (self.locationManager?.isSustainingBackground ?? false)
            || (self.observerManager?.isSustainingBackground ?? false)
            || (self.exportBackgroundDownloadCoordinator?.isSustainingBackground ?? false)
        return FinishSyncingCoordinator.cardState(
            isPaired: self.appConfig.isPaired,
            isConnected: self.tunnelManager.state.isConnected,
            isStalled: self.connectionStallMonitor.isStalled,
            isSustaining: isSustaining,
            isCapable: coordinator.isCapable,
            isBackgroundRefreshAvailable: coordinator.isBackgroundRefreshAvailable,
            backlog: totals.failed + totals.pending,
            sendableBytes: sendableBytes,
            hasLargeImport: self.shareTransferHolder.hasLargeBackgroundImportCandidate,
            isFinishing: coordinator.isFinishing,
            lastOutcome: coordinator.lastOutcome,
            availability: coordinator.availability,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation
        )
    }

    @ViewBuilder
    private var backgroundSyncSection: some View {
        if let coordinator = self.finishSyncingCoordinator,
           self.backgroundSyncCardState != .hidden
        {
            Section {
                BackgroundSyncCard(
                    state: self.backgroundSyncCardState,
                    accessibilityPrefix: "shell.pane.status.backgroundSync",
                    onStart: { coordinator.submit() },
                    onDismiss: { coordinator.dismissOutcome() }
                )
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
    }

    private var yourJournalSection: some View {
        Section {
            if self.pillState == .stalled {
                let stalledRows = StatusPaneStallJournal.rows(
                    tryAgain: StatusPaneStallTryAgain.resolve(self.tunnelManager.state),
                    hasDisplayableLastHeard: self.connectionStallMonitor.displayableLastHeardAt != nil,
                    hasTriedAddresses: self.triedAddresses != nil
                )
                ForEach(Array(stalledRows.enumerated()), id: \.offset) { index, row in
                    self.renderStalledRow(row, carriesDegraded: index == 0)
                }
            }

            if self.pillState != .stalled {
                switch self.leadModel.region {
                case .confirmMark(let title, let identifier):
                    Button(action: self.confirmMarkTapped) {
                        Text(title)
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier(identifier)
                case .status(let title, let identifier, let accessibilityValue):
                    Text(title)
                        .font(.body.weight(.semibold))
                        .accessibilityIdentifier(identifier)
                        .accessibilityValue(accessibilityValue)
                case .pairAgain:
                    NavigationLink(value: ShellDestination.pairFlow) {
                        Text(SourceVocabulary.stallPairAgainLabel)
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityIdentifier(self.leadModel.region.accessibilityIdentifier)
                case .stalled:
                    EmptyView()
                }
            }

            if self.pillState != .stalled {
                if self.showsConnectionDetails {
                    LabeledContent(
                    AppStrings.ios_home_panecontent3(),
                        value: self.shellStatusContext.via == .lan ? AppStrings.ios_home_panecontent12_native() : AppStrings.ios_home_throughtherelay()
                    )
                    LabeledContent(AppStrings.ios_home_panecontent9(), value: self.serverHost)
                    LabeledContent(AppStrings.ios_home_panecontent8()) {
                        Text(self.shellStatusContext.connectedSince, style: .timer)
                    }
                    LabeledContent(SourceVocabulary.transferRateLabel) {
                        Text(
                            self.transferRate > 0
                                ? SourceVocabulary.transferRateValue(bytesPerSecond: self.transferRate)
                                : SourceVocabulary.transferRateIdle
                        )
                    }
                    .accessibilityIdentifier("shell.pane.status.transferRate")
                    if self.leadModel.showsStandingSyncFootnote {
                        Text(SourceVocabulary.standingSyncFootnote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("shell.pane.status.syncFootnote")
                    }
                } else if self.pillState != .refused, let tried = self.triedAddresses {
                    self.renderTriedAddresses(tried)
                }
            }

            ForEach(self.tunnelManager.unknownJournals) { notice in
                UnknownJournalRow(notice: notice, yourJournal: self.yourJournalIdentity)
            }
        } header: {
            Text(self.justCopiedSnapshot ? AppStrings.ios_diagnostics_copied() : SourceVocabulary.yourJournalSection)
                .foregroundStyle(Color(uiColor: .label))
                .onLongPressGesture {
                    self.copySnapshot()
                }
                .accessibilityHint(AppStrings.ios_home_panecontent2())
        }
    }

    private var paneContent: some View {
        PaneList {
            self.leadSection
            // When only the owner can move things on, the action comes before everything it holds up.
            if self.appConfig.isPaired && self.leadModel.region.isOwnerAction {
                self.yourJournalSection
            }
            self.backgroundSyncSection
            self.whatIsWaitingSection
            if !self.appConfig.isPaired {
                Section {
                    JournalSetupRoute(createIdentifier: "status.createJournal") {
                        Button {
                            if self.presentation.isPhoneModal {
                                let router = self.pairFlowRouter
                                self.dismiss()
                                Task { @MainActor in router.present(.ceremony) }
                            } else {
                                self.pairFlowRouter.present(.ceremony)
                            }
                        } label: {
                            JournalSetupPairLabel()
                        }
                        .accessibilityIdentifier("status.alreadyHaveOne")
                    }
                    .frame(maxWidth: .infinity)
                }
                // The doors are cards of their own; a row card around them would nest a card in a card.
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            }
            self.intakeSection
            if self.appConfig.isPaired && !self.leadModel.region.isOwnerAction {
                self.yourJournalSection
            }

            Section {
                Toggle(SourceVocabulary.problemReportsToggle, isOn: Binding(
                    get: { self.problemReportsManager.isEnabled },
                    set: { enabled in
                        UserSettings.problemReportsEnabled = enabled
                        self.problemReportsManager.setEnabled(enabled)
                    }
                ))
                .accessibilityIdentifier("shell.pane.status.problemReports.toggle")
                .accessibilityHint(SourceVocabulary.problemReportsToggleHint)

                NavigationLink(value: ShellDestination.problemReports) {
                    HStack {
                        Text(SourceVocabulary.problemReportsRow)
                        Spacer()
                        Text("\(self.problemReportsManager.reports.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("shell.pane.status.problemReports")
                .accessibilityHint(SourceVocabulary.problemReportsRowHint)
                .hoverEffect(.highlight)

                LabeledContent(AppStrings.ios_home_panecontent7(), value: "\(self.tunnelManager.reconnectCount)")
                    .accessibilityLabel(AppStrings.ios_home_panecontent6("\(self.tunnelManager.reconnectCount)"))

                LabeledContent(AppStrings.ios_home_panecontent4()) {
                    Text(networkStatusText(self.tunnelManager.currentPathStatus))
                }
                .accessibilityLabel(AppStrings.ios_home_panecontent5("\(networkStatusText(self.tunnelManager.currentPathStatus))"))

                LabeledContent(SourceVocabulary.journalTunnel) {
                    Text(self.tunnelManager.state.isConnected ? AppStrings.ios_app_watchpanelrunning() : AppStrings.ios_statuspane_na())
                        .foregroundStyle(self.tunnelManager.state.isConnected ? .primary : .secondary)
                }
                .accessibilityLabel(self.tunnelManager.state.isConnected ? AppStrings.ios_status_tunnel_running_spoken() : AppStrings.ios_status_tunnel_unavailable_spoken())

                if self.tunnelManager.state.isConnected {
                    Button {
                        Task {
                            await self.runProbe()
                        }
                    } label: {
                        HStack {
                            Text(SourceVocabulary.checkConnection)
                            Spacer()
                            if self.isProbing {
                                ProgressView()
                                    .controlSize(.small)
                            } else if let result = self.probeDisplay {
                                Text(result)
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(self.probeDisplayColor)
                            }
                        }
                    }
                    .disabled(self.isProbing || !self.tunnelManager.state.isConnected)
                    .accessibilityLabel(SourceVocabulary.checkConnection)
                    .accessibilityHint(self.isProbing ? AppStrings.ios_home_panecontent13_native() : AppStrings.ios_home_taptotestconnectionhealth())
                    .accessibilityIdentifier("shell.pane.status.checkConnection")
                    .hoverEffect(.highlight)
                }

                NavigationLink(value: ShellDestination.onThisDevice) {
                    Text(SourceVocabulary.onThisPhone)
                }
                .accessibilityIdentifier("status.onThisDeviceEntry")
                .accessibilityHint(AppStrings.ios_home_body())
                .hoverEffect(.highlight)

                NavigationLink(value: ShellDestination.diagnostics) {
                    Text(AppStrings.ios_home_panecontent())
                }
                .accessibilityIdentifier("shell.pane.status.diagnostics")
                .hoverEffect(.highlight)
            } header: {
                Text(AppStrings.ios_home_watchdiagnosticsblocktitle())
                    .foregroundStyle(Color(uiColor: .label))
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.deckGround.ignoresSafeArea())
        .navigationTitle(self.headingString)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if self.presentation.isPhoneModal {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppStrings.ios_home_done()) {
                        self.dismiss()
                    }
                }
            }
            ToolbarItem(placement: .principal) {
                Text(self.headingString)
                    .paneBarTitle()
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("shell.pane.status.heading")
                    .accessibilityFocused(self.$headingFocused)
            }
        }
        .accessibilityIdentifier("shell.pane.status")
#if DEBUG
        .overlay(alignment: .topLeading) {
            UITestStateProbe(identifier: "shell.pane.status.leadState.\(self.pillState.uiTestStateName)")
        }
#endif
        .onAppear {
            self.headingFocused = true
            self.sourceIntake?.reload()
        }
        .onDisappear { self.snapshotCopyTask?.cancel() }
        .task(id: self.scenePhase == .active) {
            guard self.scenePhase == .active else { return }
            await self.refreshTransferRate()
        }
    }

    private func refreshTransferRate() async {
        while !Task.isCancelled {
            self.transferRate = aggregateTransferBytesPerSecond(
                mirror: self.transferStatusMirror ?? self.mobileSegmentTransferHolder.mirror,
                now: Date()
            )
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func runProbe() async {
        self.isProbing = true
        let result = await self.tunnelManager.probeConnection()
        self.isProbing = false
        guard let (alive, latency) = result else { return }
        let milliseconds = Int(latency.components.seconds) * 1000
            + Int(latency.components.attoseconds / 1_000_000_000_000_000)
        self.probeAlive = alive
        self.probeMilliseconds = milliseconds
        self.probeCheckedAt = Date()
        if UserSettings.haptics {
            UINotificationFeedbackGenerator().notificationOccurred(alive ? .success : .warning)
        }
    }

    private func copySnapshot() {
        self.snapshotCopyTask?.cancel()
        self.snapshotCopyTask = Task {
            UIPasteboard.general.string = await diagnosticsReport(
                log: self.diagnosticLog,
                tunnel: self.tunnelManager,
                mobileSegment: self.mobileSegmentTransferHolder,
                watch: self.watchUploaderHolder,
                share: self.shareTransferHolder,
                calendar: self.calendarTransferHolder,
                now: Date()
            )
            // Said once the text is on the pasteboard, never before.
            if UserSettings.haptics {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            withAnimation(self.reduceMotion ? nil : .easeInOut) {
                self.justCopiedSnapshot = true
            }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                withAnimation(self.reduceMotion ? nil : .easeInOut) {
                    self.justCopiedSnapshot = false
                }
            }
        }
    }
}
