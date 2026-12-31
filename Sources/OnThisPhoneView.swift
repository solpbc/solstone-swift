// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

struct OnThisPhoneView: View {
    let onTurnOnSource: () -> Void
    @Environment(AppConfig.self) private var appConfig
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @State private var showingSources = false

    init(onTurnOnSource: @escaping () -> Void = {}) {
        self.onTurnOnSource = onTurnOnSource
    }

    var body: some View {
        OnThisPhoneMomentsView(
            onTurnOnSource: {
                self.onTurnOnSource()
                self.showingSources = true
            },
            journalState: dayHomeJournalState(
                isPaired: self.appConfig.isPaired,
                status: self.connectionSyncModel.status
            )
        )
        .navigationTitle(SourceVocabulary.onThisPhone)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: self.$showingSources) {
            SourcesView()
        }
    }
}

nonisolated enum LoadTrigger: String, Sendable {
    case appear
    case observerCounts
    case watchCounts
    case importCounts
    case mobileSegmentCounts
    case delivery
    case activePort
}

nonisolated struct OnThisPhoneDeliveryMarkers: Equatable, Sendable {
    let mobileSegment: Date?
    let watch: Date?
    let share: Date?
}

nonisolated enum OnThisPhoneEmptyInviteBranch: Equatable, Sendable {
    case allQuiet
    case invite(includesJournalTruth: Bool)
}

nonisolated func onThisPhoneEmptyInviteBranch(
    isJournalPaired: Bool,
    hasWelcomeFraming: Bool
) -> OnThisPhoneEmptyInviteBranch {
    if isJournalPaired && !hasWelcomeFraming {
        return .allQuiet
    }
    return .invite(includesJournalTruth: !isJournalPaired)
}

nonisolated func onThisPhoneScopeLine(
    state: DayHomeJournalState?,
    migration: OnThisPhoneMigration,
    showsAwaitingWords: Bool,
    asksToPairAgain: Bool,
    isStalled: Bool = false,
    hasHeldItems: Bool = false,
    waitingIsKnown: Bool = true,
    status: ConnectionSyncStatus = .connectedIdle
) -> String? {
    if showsAwaitingWords && state == .linkedOnline {
        return nil
    }
    switch state {
    case .linkedOffline:
        guard migration.onThisPhone + migration.needsAttention > 0 else { return nil }
        // A refused device won't reconnect by itself, so don't promise that it will.
        return asksToPairAgain ? SourceVocabulary.rePairSubline : SourceVocabulary.onThisPhoneScopeOfflinePaired
    case .linkedOnline:
        if isStalled { return SourceVocabulary.onThisPhoneScopeOfflinePaired }
        if hasHeldItems { return nil }
        if !waitingIsKnown || (migration.onThisPhone > 0 && status != .connectedTransferring) {
            return AppStrings.ios_app_onthisphonescopewaiting()
        }
        return SourceVocabulary.onThisPhoneScopeConnected
    case .noJournal, nil:
        return SourceVocabulary.onThisPhoneScope
    }
}

nonisolated func magicMomentShownCandidate(
    from snapshot: OnThisPhoneAggregateSnapshot,
    magicMomentFirstSeen: Bool,
    magicMomentDismissed: Bool,
    hasCurrentMagicMomentItem: Bool,
    isObserverPermissionDenied: Bool
) -> OnThisPhoneItem? {
    guard !magicMomentFirstSeen,
          !magicMomentDismissed,
          !hasCurrentMagicMomentItem,
          !isObserverPermissionDenied
    else {
        return nil
    }

    return snapshot.items.first
}

struct OnThisPhoneMomentsView: View {
    @Environment(AppConfig.self) private var appConfig
    @Environment(CalendarTransferHolder.self) private var calendar: CalendarTransferHolder?
    @Environment(ObsidianTransferHolder.self) private var obsidian: ObsidianTransferHolder?
    #if SOLSTONE_PHOTOS_LIBRARY
    @Environment(PhotosLibrarySourceHandle.self) private var photos: PhotosLibrarySourceHandle?
    #endif
    @Environment(ScreenshotsSourceHandle.self) private var screenshots: ScreenshotsSourceHandle?
    @Environment(FoldersSourceHandle.self) private var folders: FoldersSourceHandle?
    @Environment(SafariSourceModel.self) private var safari: SafariSourceModel?
    @Environment(ShareTransferHolder.self) private var shareTransferHolder
    @Environment(ObserverManager.self) private var observerManager
    @Environment(MobileSegmentUploader.self) private var mobileSegmentUploader
    @Environment(MobileSegmentTransferHolder.self) private var mobileSegmentTransferHolder
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @Environment(ConnectionStallMonitor.self) private var connectionStallMonitor
    @Environment(FinishSyncingCoordinator.self) private var finishSyncingCoordinator
    @Environment(LocationManager.self) private var locationManager
    @Environment(OnThisPhoneDropController.self) private var dropController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(ExportBackgroundDownloadCoordinator.self) private var exportBackgroundDownloadCoordinator: ExportBackgroundDownloadCoordinator?
    @Environment(GarminWatchManager.self) private var garminWatchManager: GarminWatchManager?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var heroCountSize: CGFloat = 56
    @AppStorage(AudioStorageKey.enrolled) private var audioEnrolled = false
    @AppStorage(AudioStorageKey.magicMomentFirstSeen) private var magicMomentFirstSeen = false
    let onTurnOnSource: () -> Void
    @State private var aggregate: OnThisPhoneAggregateSnapshot?
    @State private var showingConnectJournal = false
    @State private var backlogNudgeDismissed = UserSettings.onThisPhoneBacklogNudgeDismissed
    @State private var magicMomentItem: OnThisPhoneItem?
    @State private var magicMomentDismissed = false
    @State private var openRowID: String?
    @State private var pendingDropItem: OnThisPhoneItem?
    @State private var welcomeFraming: String?
    @State private var welcomeFramingTask: Task<Void, Never>?
    @State private var coalescer = OnThisPhoneSnapshotCoalescer()
    private let pulsePoller = HomePulsePoller()
    private let journalState: DayHomeJournalState?
    /// Something of a Garmin watch's glows is here and isn't on its way.
    private var waitingIsKnown: Bool {
        self.mobileSegmentTransferHolder.waitingIsKnown && self.safari?.waitingIsKnown != false
    }

    private var quietFallback: String? {
        guard self.waitingIsKnown else { return AppStrings.ios_liveactivity_unavailablelabel() }
        if self.watchUploaderHolder.keepsGlow || self.garminWatchManager?.keptGlow.isEmpty == false
            || (self.folders?.source.waitingCount ?? 0) > 0 {
            return SourceVocabulary.connectedLabel
        }
        return nil
    }

    init(
        onTurnOnSource: @escaping () -> Void = {},
        journalState: DayHomeJournalState? = nil
    ) {
        self.onTurnOnSource = onTurnOnSource
        self.journalState = journalState
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                let displayAggregate = self.displayAggregate
                let migration = displayAggregate.map { onThisPhoneMigration(snapshot: $0) }
                    ?? OnThisPhoneMigration(onThisPhone: 0, needsAttention: 0)
                let hasItems = displayAggregate?.items.isEmpty == false

                if let welcomeFraming = self.welcomeFraming {
                    Text(welcomeFraming)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("onThisPhone.welcomeFraming")
                }

                if hasItems,
                   !self.isShowingNotBackedUpNudge,
                   let scope = onThisPhoneScopeLine(
                       state: self.journalState,
                       migration: migration,
                       showsAwaitingWords: MarkConfirmationDisplay.showsAwaitingWords(
                           awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
                           status: self.connectionSyncModel.status,
                           isStalled: self.connectionStallMonitor.isStalled
                       ),
                       asksToPairAgain: self.tunnelManager.state.asksToPairAgain,
                       isStalled: self.connectionStallMonitor.isStalled,
                       hasHeldItems: self.finishSyncingCoordinator.hasHeldItems,
                       waitingIsKnown: self.waitingIsKnown,
                       status: self.connectionSyncModel.status
                   ) {
                    Text(scope)
                        .font(.subheadline)
                        .foregroundStyle(Color(uiColor: .label))
                }

                self.magicMomentSection

                if hasItems, self.isShowingNotBackedUpNudge {
                    self.notBackedUpNudge
                }

                if let displayAggregate = displayAggregate {
                    let otherSources = self.otherWaitingSources
                    let glowCount = self.appConfig.glowSession?.pendingCount ?? 0
                    let hasOtherSources = !otherSources.isEmpty || glowCount > 0
                    if !displayAggregate.items.isEmpty,
                       self.appConfig.isPaired,
                       !migration.isEmpty || !hasOtherSources {
                        self.statusBlock(
                            migration: migration
                        )
                    }
                    if !self.appConfig.isPaired,
                       OnThisPhoneBacklogNudge.shouldShow(items: displayAggregate.items, now: Date()),
                       !self.backlogNudgeDismissed {
                        self.agedBacklogNudge(count: displayAggregate.items.count)
                    }
                    self.finishSyncingCard
                    self.otherWaitingLinks(rows: otherSources, glowCount: glowCount)
                    self.content(snapshot: displayAggregate, hasOtherSources: hasOtherSources)
                }
            }
            .paneColumn()
            .padding()
            .frame(maxWidth: .infinity)
        }
            .overlay(alignment: .bottom) {
                VStack(spacing: 8) {
                    self.dropNotice
                    self.dropSnackbar
                }
                .padding()
            }
            .confirmationDialog(
                SourceVocabulary.onThisPhoneDropConfirmTitle,
                isPresented: self.isPresentingSwipeDropConfirm,
                titleVisibility: .visible,
                presenting: self.pendingDropItem
            ) { item in
                Button(SourceVocabulary.drop, role: .destructive) {
                    self.requestDrop(item)
                }
                .accessibilityIdentifier("onThisPhone.swipe.drop.confirm")

                Button(SourceVocabulary.cancel, role: .cancel) {}
            } message: { item in
                Text(SourceVocabulary.onThisPhoneDropConfirmMessage(sendState: item.sendState, others: self.dropOthers(of: item, among: self.aggregate?.items ?? [])))
            }
            .animation(self.reduceMotion ? nil : .snappy(duration: 0.2), value: self.dropController.surfaced?.id)
            .animation(self.reduceMotion ? nil : .snappy(duration: 0.2), value: self.dropController.notice?.id)
            .accessibilityIdentifier("onThisPhone.surface")
            .onAppear {
                self.backlogNudgeDismissed = UserSettings.onThisPhoneBacklogNudgeDismissed
                Task { await self.loadSnapshot(trigger: .appear) }
                self.refreshWelcomeFraming()
            }
            .onChange(of: self.mobileSegmentTransferHolder.pendingCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .observerCounts) }
            }
            .onChange(of: self.mobileSegmentTransferHolder.failedCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .observerCounts) }
            }
            .onChange(of: self.watchUploaderHolder.pendingCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .watchCounts) }
            }
            .onChange(of: self.watchUploaderHolder.failedCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .watchCounts) }
            }
            .onChange(of: self.calendar?.pendingCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .observerCounts) }
            }
            .onChange(of: self.obsidian?.pendingCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .observerCounts) }
            }
            .onChange(of: self.shareTransferHolder.pendingCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .importCounts) }
            }
            // `failedCount` leaves reviews out, so one that expired or was dropped needs its own say.
            .onChange(of: [
                self.shareTransferHolder.failedCount,
                self.shareTransferHolder.readyToReviewCount,
                self.shareTransferHolder.reviewExpiredCount,
            ]) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .importCounts) }
            }
            .onChange(of: self.mobileSegmentUploader.pendingCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .mobileSegmentCounts) }
            }
            .onChange(of: self.mobileSegmentUploader.failedCount) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .mobileSegmentCounts) }
            }
            .onChange(of: self.deliveryMarkers) { _, _ in
                self.coalescer.schedule { await self.loadSnapshot(trigger: .delivery) }
            }
            .onChange(of: self.tunnelManager.activeConnection?.port) { _, _ in
                Task { await self.loadSnapshot(trigger: .activePort) }
                self.refreshWelcomeFraming()
            }
            .onDisappear {
                self.coalescer.cancel()
            }
            .sheet(isPresented: self.$showingConnectJournal) {
                JournalLivesSheet(isPresented: self.$showingConnectJournal)
            }
    }
}

private extension OnThisPhoneMomentsView {
    var deliveryMarkers: OnThisPhoneDeliveryMarkers {
        OnThisPhoneDeliveryMarkers(
            mobileSegment: self.mobileSegmentTransferHolder.lastUploadAt,
            watch: self.watchUploaderHolder.lastUploadAt,
            share: self.shareTransferHolder.lastUploadAt
        )
    }

    var displayAggregate: OnThisPhoneAggregateSnapshot? {
        self.aggregate?.filteringOutPending(self.dropController.hiddenIDs)
    }

    var isPresentingSwipeDropConfirm: Binding<Bool> {
        Binding(
            get: {
                self.pendingDropItem != nil
            },
            set: { isPresented in
                if !isPresented {
                    self.pendingDropItem = nil
                }
            }
        )
    }

    @ViewBuilder
    var magicMomentSection: some View {
        if let magicMomentItem, !self.magicMomentDismissed {
            self.magicMomentShownCard(item: magicMomentItem)
        } else if self.shouldShowMagicMomentPending {
            self.magicMomentPendingCard
        }
    }

    var isShowingMagicMomentSection: Bool {
        if self.magicMomentItem != nil && !self.magicMomentDismissed {
            return true
        }
        return self.shouldShowMagicMomentPending
    }

    var isShowingNotBackedUpNudge: Bool {
        !self.appConfig.isPaired && !self.isShowingMagicMomentSection
    }

    var shouldShowMagicMomentPending: Bool {
        guard self.audioEnrolled,
              !self.magicMomentFirstSeen,
              !self.magicMomentDismissed,
              self.magicMomentItem == nil,
              self.displayAggregate?.items.contains(where: { $0.sourceKind == .audio }) == false
        else {
            return false
        }

        switch self.observerManager.state {
        case .starting, .active:
            return true
        case .idle, .stopping, .microphoneTaken, .error:
            return false
        }
    }

    @ViewBuilder
    func statusBlock(
        migration: OnThisPhoneMigration
    ) -> some View {
        let headline = onThisPhoneHeadline(
            migration: migration,
            isPaired: self.appConfig.isPaired,
            isConnected: self.tunnelManager.state.isConnected,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation,
            isStalled: self.connectionStallMonitor.isStalled,
            connectionStatus: self.connectionSyncModel.status
        )

        NavigationLink {
            DiagnosticsView().shellSurface(tint: .cardLink)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 12) {
                    switch headline.role {
                    case .syncing:
                        self.statusHero(count: headline.onThisPhone)
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(Color("SendState/Sending/Foreground"))
                            Text(SourceVocabulary.syncingPulse)
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(Color("SendState/Sending/Foreground"))
                        .accessibilityElement(children: .combine)
                    case .waiting:
                        self.statusHero(count: headline.onThisPhone)
                        Text(SourceVocabulary.waitingToSync)
                            .font(.subheadline)
                            .foregroundStyle(Color(uiColor: .label))
                    case .awaitingMarkConfirmation:
                        self.statusHero(count: headline.onThisPhone)
                        Text(SourceVocabulary.awaitingMarkConfirmationLine)
                            .font(.subheadline)
                            .foregroundStyle(Color(uiColor: .label))
                    case .offline:
                        self.statusHero(count: headline.onThisPhone)
                        Text(SourceVocabulary.offlineSafeLine)
                            .font(.subheadline)
                            .foregroundStyle(Color(uiColor: .label))
                    case .upToDate:
                        VStack(alignment: .leading, spacing: 4) {
                            Text(self.quietFallback ?? SourceVocabulary.syncedHeadline)
                                .font(.headline)
                            if self.quietFallback == nil {
                                Text(SourceVocabulary.syncedBody)
                                    .font(.subheadline)
                                    .foregroundStyle(Color(uiColor: .label))
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("onThisPhone.status.headline")
                    case .needsAttentionOnly, .none:
                        EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("onThisPhone.status")
        .accessibilityHint(AppStrings.ios_app_statusblock())
    }

    func statusHero(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            let backlog = WatchAwareBacklog(count, known: self.waitingIsKnown)
            Text(backlog.countText ?? "")
                .accessibilityLabel(self.waitingIsKnown ? String(count) : backlog.spokenCount)
                .font(.system(size: self.heroCountSize, weight: .bold))
                .foregroundStyle(.primary)
                .accessibilityIdentifier("onThisPhone.status.headline")
            Text(SourceVocabulary.migrationStageOnThisPhone)
                .font(.subheadline)
                .foregroundStyle(Color(uiColor: .label))
        }
        .accessibilityElement(children: .combine)
    }

    func magicMomentShownCard(item: OnThisPhoneItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.circle")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 6) {
                    Text(SourceVocabulary.magicMomentShownHeadline)
                        .font(.headline)
                    Text(SourceVocabulary.magicMomentShownBody(isJournalPaired: self.appConfig.isPaired))
                        .font(.subheadline)
                        .foregroundStyle(Color(uiColor: .label))
                }

                Spacer(minLength: 0)

                self.magicMomentDismissButton
            }

            if let duration = OnThisPhoneItem.formattedDuration(item.audioDurationS) {
                Text(duration)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .label))
                    .accessibilityIdentifier("magicMoment.duration")
            }

            if !self.appConfig.isPaired {
                Button(SourceVocabulary.magicMomentShownSecondary) {
                    self.showingConnectJournal = true
                }
                .buttonStyle(BrandProminentButtonStyle())
                .controlSize(.regular)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("magicMoment.connectJournal")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("magicMoment.card")
    }

    var magicMomentPendingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "ear")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 6) {
                    Text(SourceVocabulary.magicMomentPendingHeadline)
                        .font(.headline)
                    Text(SourceVocabulary.magicMomentPendingBody)
                        .font(.subheadline)
                        .foregroundStyle(Color(uiColor: .label))
                }

                Spacer(minLength: 0)

                self.magicMomentDismissButton
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("magicMoment.card")
    }

    var magicMomentDismissButton: some View {
        Button {
            self.magicMomentDismissed = true
        } label: {
            Image(systemName: "xmark")
                .font(.footnote.weight(.bold))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(BrandQuietButtonStyle())
        .controlSize(.regular)
        .accessibilityLabel(AppStrings.ios_app_dismiss())
        .accessibilityIdentifier("magicMoment.dismiss")
    }

    var notBackedUpNudge: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "info.circle")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.accentColor)

            Text(SourceVocabulary.onThisPhoneNotBackedUp)
                .font(.subheadline)
                .foregroundStyle(Color(uiColor: .label))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("onThisPhone.notBackedUp")

            Spacer(minLength: 0)

            Button(AppStrings.ios_app_journallivesconnectaction()) {
                self.showingConnectJournal = true
            }
            .buttonStyle(BrandProminentButtonStyle())
            .controlSize(.regular)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityIdentifier("onThisPhone.connectJournal")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var finishSyncingCardState: FinishSyncingCoordinator.CardState {
        let totals = self.finishSyncingCoordinator.liveSendableTotals()
        let sendableBytes = self.finishSyncingCoordinator.liveSendableBytes()
        let isSustaining = self.locationManager.isSustainingBackground
            || self.observerManager.isSustainingBackground
            || (self.exportBackgroundDownloadCoordinator?.isSustainingBackground ?? false)
        return FinishSyncingCoordinator.cardState(
            isPaired: self.appConfig.isPaired,
            isConnected: self.tunnelManager.state.isConnected,
            isStalled: self.connectionStallMonitor.isStalled,
            isSustaining: isSustaining,
            isCapable: self.finishSyncingCoordinator.isCapable,
            isBackgroundRefreshAvailable: self.finishSyncingCoordinator.isBackgroundRefreshAvailable,
            backlog: totals.failed + totals.pending,
            sendableBytes: sendableBytes,
            hasLargeImport: self.shareTransferHolder.hasLargeBackgroundImportCandidate,
            isFinishing: self.finishSyncingCoordinator.isFinishing,
            lastOutcome: self.finishSyncingCoordinator.lastOutcome,
            availability: self.finishSyncingCoordinator.availability,
            awaitingMarkConfirmation: self.appConfig.awaitingMarkConfirmation
        )
    }

    @ViewBuilder
    var finishSyncingCard: some View {
        if self.finishSyncingCardState != .hidden {
            BackgroundSyncCard(
                state: self.finishSyncingCardState,
                accessibilityPrefix: "onThisPhone.finishSyncing",
                onStart: { self.finishSyncingCoordinator.submit() },
                onDismiss: { self.finishSyncingCoordinator.dismissOutcome() }
            )
        }
    }

    func agedBacklogNudge(count: Int) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "clock")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.accentColor)

            Text(SourceVocabulary.onThisPhoneAgedBacklog(count: count))
                .font(.subheadline)
                .foregroundStyle(Color(uiColor: .label))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("onThisPhone.agedBacklog")

            Spacer(minLength: 0)

            Button {
                UserSettings.onThisPhoneBacklogNudgeDismissed = true
                self.backlogNudgeDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.bold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(BrandQuietButtonStyle())
            .controlSize(.regular)
            .accessibilityLabel(AppStrings.ios_app_dismiss())
            .accessibilityIdentifier("onThisPhone.agedBacklog.dismiss")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// The kinds that go with `item` when it is dropped, its own left out.
    func dropOthers(of item: OnThisPhoneItem, among items: [OnThisPhoneItem]) -> [OnThisPhoneSourceKind] {
        item.dropKinds(among: items).filter { $0 != item.sourceKind }
    }

    @ViewBuilder
    var dropNotice: some View {
        if let notice = self.dropController.notice {
            self.dropBar {
                Text(notice.text)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onThisPhone.drop.notice")
                Spacer(minLength: 0)
            }
            // Its time runs only while the app is on screen.
            .task(id: self.scenePhase == .active ? notice.id : nil) {
                guard self.scenePhase == .active else { return }
                AccessibilityNotification.Announcement(notice.text).post()
                await self.dropController.noticeShown(notice.id)
            }
        }
    }

    func dropBar(@ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 12, content: content)
            .padding(12)
            .paneColumn()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
            }
            .transition(self.reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    var dropSnackbar: some View {
        if let surfaced = self.dropController.surfaced {
            let snackbarText = SourceVocabulary.onThisPhoneDropSnackbar(descriptor: surfaced.descriptor)
            self.dropBar {
                Text(snackbarText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onThisPhone.drop.snackbar")

                Spacer(minLength: 0)

                Button(SourceVocabulary.undo) {
                    self.dropController.undo(id: surfaced.id)
                }
                .buttonStyle(BrandProminentButtonStyle())
                .controlSize(.regular)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("onThisPhone.drop.undo")
            }
        }
    }

    /// These sources contribute to the transfer total but have no item rows in the snapshot.
    var otherWaitingSources: [StatusPaneWaitingRow] {
        var rows = [
            StatusPaneWaitingRow(source: .screenshots, count: self.screenshots?.source.waitingCount ?? 0),
            StatusPaneWaitingRow(source: .folders, count: self.folders?.source.displayWaitingCount ?? 0),
            StatusPaneWaitingRow(source: .safari, count: self.safari?.waitingCount ?? 0),
        ]
        #if SOLSTONE_PHOTOS_LIBRARY
        rows.append(StatusPaneWaitingRow(source: .photos, count: self.photos?.source.outboxWaitingCount ?? 0))
        #endif
        return rows.filter { $0.count > 0 || ($0.source == .safari && self.safari?.waitingIsKnown == false) }
    }

    @ViewBuilder
    func otherWaitingLinks(rows: [StatusPaneWaitingRow], glowCount: Int) -> some View {
        ForEach(rows, id: \.id) { row in
            NavigationLink(value: row.destination) {
                self.waitingLabel(
                    row.name,
                    detail: row.source == .safari && self.safari?.waitingIsKnown == false
                        ? SafariVocabulary.unreadableCompact
                        : LocalWaiting.title(row.count, known: true)
                )
            }
            .accessibilityIdentifier("onThisPhone.waiting.\(row.id)")
        }
        if glowCount > 0 {
            NavigationLink {
                GlowSettings()
            } label: {
                self.waitingLabel(AppStrings.ios_glow_settings_title(), detail: LocalWaiting.title(glowCount, known: true))
            }
            .accessibilityIdentifier("onThisPhone.waiting.glow")
        }
    }

    func waitingLabel(_ source: String, detail: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                ShellTitle(source)
                Text(detail).font(.subheadline).foregroundStyle(Color(uiColor: .label))
            }
            Spacer()
            Image(systemName: "chevron.right")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .foregroundStyle(.primary)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    func content(snapshot: OnThisPhoneAggregateSnapshot, hasOtherSources: Bool) -> some View {
        if snapshot.items.isEmpty && !hasOtherSources {
            switch onThisPhoneEmptyInviteBranch(
                isJournalPaired: self.appConfig.isPaired,
                hasWelcomeFraming: self.welcomeFraming != nil
            ) {
            case .allQuiet:
                VStack(alignment: .leading, spacing: 12) {
                    Image("SolWordmark")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 18, height: 18)
                        .opacity(0.55)

                    Text(self.quietFallback ?? SourceVocabulary.onThisPhoneAllQuietHeadline)
                        .font(.headline)

                    if self.quietFallback == nil {
                        Text(SourceVocabulary.onThisPhoneAllQuietBody)
                            .font(.subheadline)
                            .foregroundStyle(Color(uiColor: .label))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("onThisPhone.allQuiet")
            case .invite(let includesJournalTruth):
                self.emptyInvite(includesJournalTruth: includesJournalTruth)
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(LocalMemoryGroup.group(snapshot.items)) { group in
                    VStack(spacing: 2) {
                        ForEach(group.facets) { item in
                            SwipeToDropRow(
                                item: item,
                                dropOthers: self.dropOthers(of: item, among: group.facets),
                                openRowID: self.$openRowID,
                                onRequestRetry: { item in await self.requestRetry(item) },
                                onRequestDrop: { item in self.requestDrop(item) },
                                onDrop: { item in self.pendingDropItem = item }
                            )
                        }
                    }
                }
            }
        }
    }

    func emptyInvite(includesJournalTruth: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SourceVocabulary.onThisPhoneEmpty)
                .font(.subheadline)
                .foregroundStyle(Color(uiColor: .label))

            Button {
                self.onTurnOnSource()
            } label: {
                Label(SourceVocabulary.onThisPhoneTurnOnSourceButton, systemImage: "square.stack.3d.up")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(BrandProminentButtonStyle())
            .controlSize(.regular)
            .accessibilityIdentifier("onThisPhone.turnOnSource")

            if includesJournalTruth {
                Text(SourceVocabulary.onThisPhoneTruthLine)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("onThisPhone.truthLine")

                CreateJournalButton(identifier: "onThisPhone.createJournal").buttonStyle(JournalSetupPrimaryButtonStyle())
                Button {
                    self.showingConnectJournal = true
                } label: {
                    Text(SourceVocabulary.onThisPhoneConnectJournalButton)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(uiColor: .label))
                .accessibilityIdentifier("onThisPhone.connectJournalButton")
            }
        }
    }

    private func requestDrop(_ item: OnThisPhoneItem) {
        guard let dropID = item.dropID, let commit = makeDropCommit(
            for: item,
            share: self.shareTransferHolder,
            transferEngine: self.mobileSegmentTransferHolder.transferEngine,
            mobileSegmentUploader: self.mobileSegmentUploader,
            removeWatchStaging: self.watchUploaderHolder.removeStaging
        ) else {
            return
        }
        let transferEngine = self.mobileSegmentTransferHolder.transferEngine
        self.dropController.requestDrop(
            id: dropID,
            descriptor: item.dropDescriptor(kinds: item.dropKinds(among: self.aggregate?.items ?? [])),
            hold: { await transferEngine.holdForDrop(itemID: dropID) },
            release: { await transferEngine.releaseDrop(itemID: dropID) },
            commit: commit
        )
    }

    private func requestRetry(_ item: OnThisPhoneItem) async -> Bool {
        guard let commit = makeRetryCommit(
            for: item,
            share: self.shareTransferHolder,
            transferEngine: self.mobileSegmentTransferHolder.transferEngine,
            mobileSegmentUploader: self.mobileSegmentUploader
        ) else {
            return false
        }
        return await commit()
    }

    func loadSnapshot(trigger: LoadTrigger) async {
        let interval = DrainSignpost.begin(
            .aggregateRefresh,
            source: .view,
            fields: DrainFields(trigger: trigger.rawValue)
        )
        let aggregate = await OnThisPhoneSnapshotAggregator.snapshot(
            share: self.shareTransferHolder,
            mobileSegmentUploader: self.mobileSegmentUploader,
            transferEngine: self.mobileSegmentTransferHolder.transferEngine
        )
        self.aggregate = aggregate
        let displayAggregate = self.displayAggregate ?? aggregate
        self.updateMagicMoment(from: displayAggregate)
        DrainSignpost.end(
            interval,
            source: .view,
            fields: DrainFields(
                status: "success",
                items: aggregate.items.count,
                published: true,
                sources: aggregate.sources.count,
                failedSources: aggregate.failedSourceCount
            )
        )
    }

    private func refreshWelcomeFraming() {
        self.welcomeFramingTask?.cancel()
        guard let port = self.tunnelManager.activeConnection?.port else {
            self.welcomeFraming = nil
            return
        }
        self.welcomeFramingTask = Task {
            let framing = await self.pulsePoller.fetch(localPort: port)
            guard !Task.isCancelled else { return }
            self.welcomeFraming = framing
        }
    }

    func updateMagicMoment(from snapshot: OnThisPhoneAggregateSnapshot) {
        guard let item = magicMomentShownCandidate(
            from: snapshot,
            magicMomentFirstSeen: self.magicMomentFirstSeen,
            magicMomentDismissed: self.magicMomentDismissed,
            hasCurrentMagicMomentItem: self.magicMomentItem != nil,
            isObserverPermissionDenied: self.observerManager.state == .error(.permissionDenied)
        ) else {
            return
        }

        self.magicMomentItem = item
        self.magicMomentFirstSeen = true
    }
}

private struct SwipeToDropRow: View {
    let item: OnThisPhoneItem
    let dropOthers: [OnThisPhoneSourceKind]
    @Binding var openRowID: String?
    let onRequestRetry: @MainActor (OnThisPhoneItem) async -> Bool
    let onRequestDrop: @MainActor (OnThisPhoneItem) -> Void
    let onDrop: @MainActor (OnThisPhoneItem) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGFloat = 0
    @State private var dragStartOffset: CGFloat?

    private let actionWidth: CGFloat = 88
    private var maxPull: CGFloat { self.actionWidth * 1.3 }
    private var halfThreshold: CGFloat { self.actionWidth / 2 }
    private var fullSwipeThreshold: CGFloat { self.actionWidth * 1.1 }
    private var spring: Animation? {
        self.reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.88, blendDuration: 0)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            if self.canDrop {
                self.dropActionButton
            }
            self.foregroundCard
        }
        .onChange(of: self.openRowID) { _, newValue in
            self.syncOffset(openRowID: newValue)
        }
    }
}

private extension SwipeToDropRow {
    var canDrop: Bool { self.item.dropID != nil }

    var dropActionButton: some View {
        Button {
            self.promptDrop()
        } label: {
            Label {
                Text(SourceVocabulary.drop)
            } icon: {
                Image(systemName: "trash")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .frame(width: self.actionWidth)
        .frame(minHeight: 44)
        .background(Color.red, in: ShellMetrics.cardShape)
        // Drawn only while the row is pulled open: at rest the card sits exactly over it, and its
        // edge shows through as a red sliver. The row's own accessibility action covers drop.
        .opacity(self.offset < 0 ? 1 : 0)
        .allowsHitTesting(self.offset < 0)
        .accessibilityHidden(self.offset == 0)
        .accessibilityIdentifier("onThisPhone.swipe.drop.\(self.item.id)")
    }

    var foregroundCard: some View {
        NavigationLink {
            OnThisPhoneItemDetailView(item: self.item, dropOthers: self.dropOthers, onRequestRetry: { item in
                await self.onRequestRetry(item)
            }) { item in
                self.onRequestDrop(item)
            }
            .shellSurface(tint: .cardLink)
        } label: {
            OnThisPhoneRow(item: self.item)
                .simultaneousGesture(self.dragGesture, isEnabled: self.canDrop)
                .accessibilityActions {
                    if self.canDrop {
                        Button(SourceVocabulary.onThisPhoneDropFromPhone) { self.promptDrop() }
                    }
                }
        }
        .buttonStyle(.plain)
        .offset(x: self.offset)
        .simultaneousGesture(
            TapGesture()
                .onEnded {
                    self.openRowID = nil
                }
        )
    }

    var dragGesture: some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                guard value.translation.width < 0 || self.dragStartOffset != nil else { return }
                if self.dragStartOffset == nil {
                    self.dragStartOffset = self.offset
                    self.openRowID = self.item.id
                }
                let proposed = (self.dragStartOffset ?? 0) + value.translation.width
                self.offset = min(0, max(-self.maxPull, proposed))
            }
            .onEnded { value in
                self.dragStartOffset = nil
                if value.translation.width < -self.fullSwipeThreshold {
                    self.openRowID = nil
                    withAnimation(self.spring) {
                        self.offset = 0
                    }
                    self.onDrop(self.item)
                } else if self.offset < -self.halfThreshold {
                    self.openRowID = self.item.id
                    withAnimation(self.spring) {
                        self.offset = -self.actionWidth
                    }
                } else {
                    self.openRowID = nil
                    withAnimation(self.spring) {
                        self.offset = 0
                    }
                }
            }
    }

    func promptDrop() {
        self.openRowID = nil
        withAnimation(self.spring) {
            self.offset = 0
        }
        self.onDrop(self.item)
    }

    func syncOffset(openRowID: String?) {
        guard self.dragStartOffset == nil else { return }
        if openRowID != self.item.id {
            withAnimation(self.spring) {
                self.offset = 0
            }
        } else {
            withAnimation(self.spring) {
                self.offset = -self.actionWidth
            }
        }
    }
}

nonisolated func shouldShowChip(_ state: OnThisPhoneSendState) -> Bool {
    switch state {
    case .needsAttention, .inYourJournal, .readyToReview, .reviewExpired:
        true
    case .savedOnThisPhone, .sending:
        false
    }
}

private struct OnThisPhoneRow: View {
    let item: OnThisPhoneItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(SourceVocabulary.onThisPhoneSourceName(for: self.item.sourceKind))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if let badgeLabel = self.item.audioSourceBadgeLabel {
                    onThisPhoneAudioSourceBadge(badgeLabel)
                }
                Spacer(minLength: 8)
                Text(self.item.rowTimestampText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }

            Text(self.item.rowDescriptorText)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let size = OnThisPhoneItemDetailPresentation.sizeText(bytes: self.item.bytes) {
                Text(size).font(.caption).foregroundStyle(.secondary)
            }
            if shouldShowChip(self.item.sendState) {
                SendStateChip(state: self.item.sendState)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.deckSurface, in: ShellMetrics.cardShape)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(self.item.voiceOverText)
        .accessibilityValue(OnThisPhoneItemDetailPresentation.sizeText(bytes: self.item.bytes) ?? "")
        .accessibilityIdentifier("onThisPhone.row.\(self.item.id)")
    }
}

/// Keep an interval's facets together while preserving each preview and the existing group drop.
nonisolated struct LocalMemoryGroup: Identifiable {
    let id: String
    var facets: [OnThisPhoneItem]

    static func group(_ items: [OnThisPhoneItem]) -> [Self] {
        var groups: [Self] = []
        var indices: [String: Int] = [:]
        for item in items {
            let key = item.dropGroupID ?? item.id
            if let index = indices[key] {
                groups[index].facets.append(item)
            } else {
                indices[key] = groups.count
                groups.append(Self(id: key, facets: [item]))
            }
        }
        return groups
    }
}
