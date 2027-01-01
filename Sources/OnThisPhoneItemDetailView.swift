// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

struct OnThisPhoneItemDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(AppConfig.self) private var appConfig
    @Environment(ObserverManager.self) private var observerManager
    @Environment(ShareTransferHolder.self) private var shareTransferHolder
    @Environment(MobileSegmentUploader.self) private var mobileSegmentUploader
    @Environment(MobileSegmentTransferHolder.self) private var mobileSegmentTransferHolder
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen: PendingJournalOpenState?

    private let openedItem: OnThisPhoneItem
    private let dropOthers: [OnThisPhoneSourceKind]
    let onRequestRetry: @MainActor (OnThisPhoneItem) async -> Bool
    let onRequestDrop: @MainActor (OnThisPhoneItem) -> Void
    @State private var followedItem: OnThisPhoneItem?
    /// It isn't here any more, so there is nothing left to do with it, and its last state no longer holds.
    @State private var isGone = false
    @State private var showingDropConfirm = false
    @State private var awaitingJournalReturn = false
    @State private var isRetrying = false
    @State private var retryFailed = false
    @AccessibilityFocusState private var openJournalFocused: Bool

    init(
        item: OnThisPhoneItem,
        dropOthers: [OnThisPhoneSourceKind] = [],
        onRequestRetry: @escaping @MainActor (OnThisPhoneItem) async -> Bool,
        onRequestDrop: @escaping @MainActor (OnThisPhoneItem) -> Void
    ) {
        self.openedItem = item
        self.dropOthers = dropOthers
        self.onRequestRetry = onRequestRetry
        self.onRequestDrop = onRequestDrop
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if self.isStateKnown {
                    self.stateChip
                }
                self.previewBlock
                self.summaryCard
                if !self.isGone {
                    self.failureBlock
                }
                if self.isStateKnown, !self.item.isStoppedForGood {
                    self.journalBlock
                }
                self.detailsBlock
                if !self.isGone {
                    self.actionsBlock
                }
            }
            .paneColumn()
            .padding()
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(OnThisPhoneItemDetailPresentation.navigationTitle(for: self.item))
        .navigationBarTitleDisplayMode(.inline)
        // The list under this page does not hand it a changed item, so the page reads its own again: once it is
        // confirmed, expired, sent again, waiting again or in the journal, the old state is untrue.
        .task(id: self.itemCounts) {
            guard let standing = try? await OnThisPhoneSnapshotAggregator.standing(
                of: self.item,
                share: self.shareTransferHolder,
                mobileSegmentUploader: self.mobileSegmentUploader,
                transferEngine: self.mobileSegmentTransferHolder.transferEngine
            ), !Task.isCancelled else { return }
            switch standing {
            case .here(let row):
                self.followedItem = row
                self.isGone = false
            case .inJournal, .gone:
                self.followedItem = self.item.left(forJournal: standing == .inJournal)
                self.isGone = true
            }
        }
    }
}

private extension OnThisPhoneItemDetailView {
    var item: OnThisPhoneItem {
        self.followedItem ?? self.openedItem
    }

    var isStateKnown: Bool {
        !self.isGone || self.item.sendState == .inYourJournal
    }

    var itemCounts: [Int] {
        [
            self.mobileSegmentTransferHolder.pendingCount,
            self.mobileSegmentTransferHolder.failedCount,
            self.mobileSegmentUploader.pendingCount,
            self.mobileSegmentUploader.failedCount,
            self.watchUploaderHolder.pendingCount,
            self.watchUploaderHolder.failedCount,
            self.shareTransferHolder.pendingCount,
            self.shareTransferHolder.failedCount,
            self.shareTransferHolder.readyToReviewCount,
            self.shareTransferHolder.reviewExpiredCount,
        ]
    }

    var stateChip: some View {
        HStack {
            Spacer(minLength: 0)
            SendStateChip(state: self.item.sendState)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    var previewBlock: some View {
        switch OnThisPhoneItemDetailPresentation.previewMode(
            sourceKind: self.item.sourceKind,
            contentType: self.item.contentType,
            hasLocalRaw: self.item.hasLocalRaw
        ) {
        case .audioPlayer:
            if let rawFileURL = self.item.rawFileURL {
                OnThisPhoneAudioPlayerView(
                    url: rawFileURL,
                    isObserverActive: self.observerManager.isCaptureActive || self.observerManager.isCaptureStopping,
                    gateHint: SourceVocabulary.audioPlaybackObserverActiveHint
                )
            }
        case .thumbnail:
            OnThisPhonePreview(item: self.item)
        case .none:
            if self.item.sourceKind == .audio, !self.item.hasLocalRaw {
                Text(SourceVocabulary.rawOriginalUnavailable)
                    .font(.subheadline)
                    .foregroundStyle(Color(uiColor: .label))
            }
        }
    }

    var summaryCard: some View {
        let summary = OnThisPhoneItemDetailPresentation.summary(for: self.item, now: Date())
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(summary.big)
                    .font(.headline)
                if let badgeLabel = self.item.audioSourceBadgeLabel {
                    onThisPhoneAudioSourceBadge(badgeLabel)
                }
            }
            Text(summary.small)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.deckSurface, in: ShellMetrics.cardShape)
    }

    @ViewBuilder
    var failureBlock: some View {
        if let failure = OnThisPhoneItemDetailPresentation.failureLegibility(for: self.item, now: Date()) {
            VStack(alignment: .leading, spacing: 4) {
                if let message = failure.message {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let lastTried = failure.lastTried {
                    Text(lastTried)
                        .font(.footnote)
                        .foregroundStyle(Color(uiColor: .label))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    var journalBlock: some View {
        let conveyURL = ConveyURL.rootURL(activeLocalPort: self.tunnelManager.activeConnection?.port)
        let availability = OnThisPhoneItemDetailPresentation.journalAvailability(
            for: self.item,
            hasConveyURL: conveyURL != nil,
            isJournalPaired: self.appConfig.isPaired,
            journalSendConfirmed: self.appConfig.journalSendConfirmed
        )

        return SourceDetailBlock(title: SourceVocabulary.yourJournalSection) {
            VStack(alignment: .leading, spacing: 10) {
                Text(availability.hint)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !self.appConfig.isPaired {
                    JournalPrerequisite(style: .embedded, usesInlineNavigationLink: true)
                } else {
                    switch availability.action {
                    case .openJournal:
                        self.openJournalButton(enabled: availability.enabled)
                    case .review(let path):
                        self.reviewButton(path: path, enabled: availability.enabled)
                    case .none:
                        EmptyView()
                    }
                }
            }
        }
    }

    func openJournalButton(enabled: Bool) -> some View {
        Button(SourceVocabulary.openJournalLink) {
            self.awaitingJournalReturn = true
            self.pendingJournalOpen?.open(path: OnThisPhoneItemDetailPresentation.journalPath(for: self.item))
        }
        .buttonStyle(BrandQuietButtonStyle())
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .disabled(!enabled)
        .accessibilityLabel(SourceVocabulary.openJournalLink)
        .accessibilityHint(AppStrings.ios_home_opensyourjournalinsidethesolstoneapp())
        .accessibilityIdentifier("onThisPhone.openJournal")
        .accessibilityFocused(self.$openJournalFocused)
        .onChange(of: self.pendingJournalOpen?.dismissCount) { _, _ in
            guard self.awaitingJournalReturn else { return }
            self.awaitingJournalReturn = false
            self.openJournalFocused = true
        }
    }

    /// Opens the journal through the shell, which checks the review again once the journal closes.
    func reviewButton(path: String, enabled: Bool) -> some View {
        Button {
            self.pendingJournalOpen?.open(path: path)
        } label: {
            Text(AppStrings.ios_app_importreviewaction())
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(BrandProminentButtonStyle())
        .disabled(!enabled)
        .accessibilityHint(AppStrings.ios_home_opensyourjournalinsidethesolstoneapp())
        .accessibilityIdentifier("onThisPhone.review.open")
    }

    var detailsBlock: some View {
        let rows = OnThisPhoneItemDetailPresentation.detailRows(for: self.item)
        return SourceDetailBlock(title: SourceVocabulary.details) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(rows) { row in
                    self.detailRow(row)
                }
            }
        }
    }

    @ViewBuilder
    func detailRow(_ row: OnThisPhoneDetailRow) -> some View {
        if self.item.audioSource == .watch,
           row.label == SourceVocabulary.onThisPhoneSourceLabel {
            NavigationLink {
                WatchSourceDetailView().shellSurface(tint: .cardLink)
            } label: {
                LabeledContent(row.label, value: row.value)
            }
            .buttonStyle(.plain)
        } else {
            LabeledContent(row.label, value: row.value)
        }
    }

    var actionsBlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            if self.item.retryAvailable {
                self.retryButton
                if self.retryFailed {
                    Text(SourceVocabulary.onThisPhoneTryNowFailed)
                        .font(.footnote)
                        .foregroundStyle(Color(uiColor: .label))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("onThisPhone.retry.failed")
                }
            }
            if self.item.canDrop {
                self.dropButton
            }
        }
    }

    var retryButton: some View {
        Button {
            Task { @MainActor in
                self.retryFailed = false
                self.isRetrying = true
                let sent = await self.onRequestRetry(self.item)
                self.isRetrying = false
                self.retryFailed = !sent
                if !sent {
                    AccessibilityNotification.Announcement(SourceVocabulary.onThisPhoneTryNowFailed).post()
                }
            }
        } label: {
            Text(self.isRetrying ? AppStrings.ios_app_stalltryinglabel() : self.retryTitle)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(BrandProminentButtonStyle())
        .disabled(self.isRetrying)
        .accessibilityIdentifier("onThisPhone.retry.button")
        .accessibilityLabel(self.retryTitle)
    }

    var retryTitle: String {
        self.item.sendState == .reviewExpired ? AppStrings.ios_app_importsendagainaction() : SourceVocabulary.tryNow
    }

    var dropButton: some View {
        Button(SourceVocabulary.onThisPhoneDropFromPhone, role: .destructive) {
            self.showingDropConfirm = true
        }
        .buttonStyle(BrandQuietButtonStyle())
        .frame(minHeight: 44)
        .accessibilityHint(AppStrings.ios_app_dropbutton())
        .accessibilityIdentifier("onThisPhone.drop.button")
        .confirmationDialog(
            SourceVocabulary.onThisPhoneDropConfirmTitle,
            isPresented: self.$showingDropConfirm,
            titleVisibility: .visible
        ) {
            Button(SourceVocabulary.drop, role: .destructive) {
                self.onRequestDrop(self.item)
                self.dismiss()
            }
            .accessibilityIdentifier("onThisPhone.drop.confirm")

            Button(SourceVocabulary.cancel, role: .cancel) {}
                .accessibilityIdentifier("onThisPhone.drop.cancel")
        } message: {
            Text(SourceVocabulary.onThisPhoneDropConfirmMessage(sendState: self.item.sendState, others: self.dropOthers))
        }
    }
}

@MainActor
func onThisPhoneAudioSourceBadge(_ label: String) -> some View {
    Text(label)
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color(.tertiarySystemFill), in: Capsule())
        .accessibilityHidden(true)
}
