// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

nonisolated func locationShowsEnrollment(state: SourceState, hasAttention: Bool) -> Bool {
    (state == .off || state == .readyToSetUp) && !hasAttention
}

nonisolated func locationRecoveryActions(for fault: SourceFault?) -> [SourceFaultAction] {
    guard let fault else { return [] }
    if fault == .locationGrantBelowTier {
        return [.openSettings, .matchToAllowed]
    }
    let action = sourceFaultAction(fault)
    return action == .none ? [] : [action]
}

nonisolated func locationShowsPauseControl(state: SourceState, isEnabled: Bool) -> Bool {
    switch state {
    case .active, .paused:
        true
    case .needsAttention:
        isEnabled
    case .off, .readyToSetUp, .enrolling, .checking:
        false
    }
}

struct LocationSourceDetailView: View {
    @Environment(AppConfig.self) private var appConfig
    @Environment(LocationManager.self) private var locationManager
    @Environment(MobileSegmentTransferHolder.self) private var mobileSegmentTransferHolder
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen: PendingJournalOpenState?
    @State private var recoveryTier: LocationTier?
    @State private var recentResult: LocationRecentResult?
    @State private var recentPort: Int?
    @State private var awaitingJournalReturn = false
    @AccessibilityFocusState private var openJournalFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if locationShowsEnrollment(state: self.locationManager.sourceState, hasAttention: self.locationManager.sourceAttention != nil) {
                    LocationEnrollmentContent(
                        manager: self.locationManager,
                        isJournalPaired: self.appConfig.isPaired
                    )
                } else {
                    self.stateContent
                }

                SourceIntakeFacts(source: .location)
            }
            .paneColumn()
            .padding()
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(LocationVocabulary.sourceDisplayName)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: self.locationManager.incompleteChoice) { _, _ in
            self.recoveryTier = nil
        }
        .task(id: self.recentKey) {
            await self.loadRecent()
        }
        .onChange(of: self.pendingJournalOpen?.dismissCount) { _, _ in
            guard self.awaitingJournalReturn else { return }
            self.awaitingJournalReturn = false
            self.openJournalFocused = true
        }
    }
}

private extension LocationSourceDetailView {
    static func faultActionHint(_ action: SourceFaultAction) -> String {
        switch action {
        case .matchToAllowed:
            AppStrings.ios_location_faultactionhint2()
        case .requestPermission:
            AppStrings.ios_location_faultactionhint()
        case .openSettings, .routeToInstallOrOpen, .none:
            AppStrings.ios_location_faultactionhint3()
        }
    }

    @ViewBuilder
    var stateContent: some View {
        if let choice = self.locationManager.incompleteChoice {
            SourceDetailBlock(title: LocationVocabulary.stateBlockTitle) {
                SourceDetailVerdictLine(state: self.locationManager.sourceState)
                SourceDetailReasonLine(message: choice.reason)
            }
            SourceDetailBlock(title: LocationVocabulary.tierBlockTitle) {
                self.choiceBlock(choice)
            }
        } else {
            SourceDetailBlock(title: LocationVocabulary.stateBlockTitle) {
                self.stateBlock
            }

            SourceDetailBlock(title: LocationVocabulary.tierBlockTitle) {
                self.tierBlock
            }
        }

        SourceDetailBlock(title: LocationVocabulary.recentBlockTitle) {
            self.recentBlock
        }

        SourceDetailBlock(title: LocationVocabulary.deliveryBlockTitle) {
            self.deliveryBlock
        }
    }

    private func choiceBlock(_ choice: LocationManager.IncompleteChoice) -> some View {
        let selected = self.recoveryTier ?? choice.tier
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(LocationTier.allCases, id: \.self) { tier in
                self.tierButton(tier)
            }
            Text(LocationVocabulary.batteryHonesty)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button(SourceVocabulary.resume) {
                guard let selected else { return }
                Task { await self.locationManager.confirmRecovery(tier: selected) }
            }
            .buttonStyle(BrandProminentButtonStyle())
            .disabled(selected == nil)
            .accessibilityIdentifier("location.choice.resume")

            if choice.paused == nil {
                Button(SourceVocabulary.pause) {
                    Task { await self.locationManager.pause() }
                }
                .buttonStyle(BrandQuietButtonStyle())
                .frame(minHeight: 44)
                .accessibilityIdentifier("location.choice.pause")
            }
        }
    }

    var stateBlock: some View {
        let sourceState = self.locationManager.sourceState
        let sharingStatus = LocationVocabulary.sharingStatus(for: self.locationManager.sharingGrant)
        let fault = locationSourceFault(
            effective: self.locationManager.sharingGrant,
            tier: self.locationManager.tier,
            paused: sourceState == .paused
        )
        let recoveryActions = locationRecoveryActions(for: fault)
        let isUnavailableRetryable: Bool = if case .error(.unavailable) = self.locationManager.state, recoveryActions.isEmpty {
            true
        } else {
            false
        }

        return VStack(alignment: .leading, spacing: 12) {
            SourceDetailVerdictLine(state: sourceState)
            SourceDetailReasonLine(message: self.locationManager.sourceAttention?.message)
            ForEach(Array(recoveryActions.enumerated()), id: \.offset) { index, action in
                if index == 0 {
                    SourceFaultActionControl(
                        action: action,
                        title: LocationDetailPresentation.faultActionTitle(action),
                        hint: Self.faultActionHint(action),
                        perform: { self.performFaultAction(action) }
                    )
                } else {
                    Button(LocationDetailPresentation.faultActionTitle(action)) {
                        self.performFaultAction(action)
                    }
                    .buttonStyle(BrandQuietButtonStyle())
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .accessibilityHint(Self.faultActionHint(action))
                }
            }
            if isUnavailableRetryable {
                Button(AppStrings.ios_migration_offline_action()) {
                    Task {
                        await self.locationManager.start(tier: self.locationManager.tier)
                    }
                }
                .buttonStyle(BrandProminentButtonStyle())
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("location.state.tryAgain")
            }

            if let subtext = sourceState.subtext(
                activeSubtext: LocationVocabulary.activeSubtext(isJournalPaired: self.appConfig.isPaired),
                isJournalPaired: self.appConfig.isPaired
            ) {
                Text(subtext)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Text(sharingStatus)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityLabel(sharingStatus.replacingOccurrences(of: " · ", with: ", "))

            if locationShowsPauseControl(state: sourceState, isEnabled: self.locationManager.isEnabled) {
                Button(self.pauseResumeLabel) {
                    Task {
                        await self.handlePauseResumeTap()
                    }
                }
                .buttonStyle(BrandQuietButtonStyle())
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .accessibilityHint(self.locationManager.sourceState == .paused ? AppStrings.ios_location_stateblock_native() : AppStrings.ios_location_pauseslocationupdatestoyour())
            }
        }
    }

    var tierBlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(self.locationManager.tier.label)
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(LocationTier.allCases, id: \.self) { tier in
                    self.tierButton(tier)
                }
            }

            Text(LocationDetailPresentation.tierFraming)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Text(LocationVocabulary.batteryHonesty)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    var recentBlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch self.recentResult {
            case .none:
                ProgressView()
            case .loaded(let items):
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.timeLabel)
                                .font(.headline)
                            Text(SourceVocabulary.shareDeliveredProgress)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(AppStrings.ios_frame_locationsourcedetailview_n173("\(item.timeLabel)", "\(SourceVocabulary.shareDeliveredProgress)"))
                    }
                }
            case .loadedEmpty:
                Text(SourceVocabulary.recentEmpty)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .unavailable:
                // The open-journal row below already says why there's nothing to show.
                EmptyView()
            case .failed:
                Text(SourceVocabulary.recentFailed)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            self.openJournalBlock
        }
    }

    var deliveryBlock: some View {
        let pending = self.mobileSegmentTransferHolder.primaryPendingCount(for: .location)
        let summary = LocationDetailPresentation.deliverySummary(pending: pending)

        return Text(summary.line)
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    var openJournalBlock: some View {
        if !self.appConfig.isPaired {
            JournalPrerequisite(style: .embedded)
        } else {
            self.journalControls
        }
    }

    private var journalControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(SourceVocabulary.openJournalLink) {
                self.awaitingJournalReturn = true
                self.pendingJournalOpen?.open(path: "/")
            }
            .buttonStyle(BrandQuietButtonStyle())
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .disabled(self.journalURL == nil)
            .accessibilityLabel(SourceVocabulary.openJournalLink)
            .accessibilityHint(AppStrings.ios_home_opensyourjournalinsidethesolstoneapp())
            .accessibilityFocused(self.$openJournalFocused)

            if self.journalURL == nil {
                Text(SourceVocabulary.notConnectedRowAffordance(isJournalPaired: self.appConfig.isPaired))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    var journalURL: URL? {
        ConveyURL.rootURL(activeLocalPort: self.tunnelManager.activeConnection?.port)
    }

    var pauseResumeLabel: String {
        self.locationManager.sourceState == .paused ? SourceVocabulary.resume : SourceVocabulary.pause
    }

    func tierButton(_ tier: LocationTier) -> some View {
        let choice = self.locationManager.incompleteChoice
        let isSelected = choice == nil ? self.locationManager.tier == tier : (self.recoveryTier ?? choice?.tier) == tier
        return Button {
            if choice != nil {
                self.recoveryTier = tier
            } else {
                Task { await self.locationManager.changeTier(tier) }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.solOrange : .secondary)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(width: 24)

                VStack(alignment: .leading) {
                    Text(tier.label)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    if choice != nil {
                        Text(tier.body)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("location.level.\(tier.rawValue)")
        .accessibilityHint(choice != nil ? "" : tier == .light ? AppStrings.ios_location_tierbutton() : tier == .balanced ? AppStrings.ios_location_tierbutton2_native() : AppStrings.ios_location_usesthecompletepicturefrom())
    }

    func handlePauseResumeTap() async {
        if self.locationManager.sourceState == .paused {
            await self.locationManager.resume()
        } else {
            await self.locationManager.pause()
        }
    }

    func performFaultAction(_ action: SourceFaultAction) {
        switch action {
        case .matchToAllowed:
            self.handleRecovery(.matchToAllowed(suggestedTier: self.locationManager.tier))
        case .requestPermission:
            Task {
                await self.locationManager.start(tier: self.locationManager.tier)
            }
        case .openSettings, .routeToInstallOrOpen, .none:
            self.handleRecovery(.openSettings)
        }
    }

    func handleRecovery(_ recovery: LocationRecovery) {
        switch recovery {
        case .openSettings:
            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
        case .matchToAllowed:
            Task {
                await self.locationManager.matchToAllowed()
            }
        }
    }

    var recentKey: LinkedDeviceIngestRecentKey {
        LinkedDeviceIngestRecentKey(
            port: self.tunnelManager.activeConnection?.port,
            deliveredCount: self.mobileSegmentTransferHolder.deliveredCount
        )
    }

    func loadRecent() async {
        // A delivery refreshes the list in place; only a new connection starts over with a spinner.
        let port = self.tunnelManager.activeConnection?.port
        if port != self.recentPort {
            self.recentResult = nil
        }
        self.recentPort = port
        let tunnelManager = self.tunnelManager
        let reconciler = LinkedDeviceIngestReconciler(activeLocalPort: { tunnelManager.activeConnection?.port })
        let result = await reconciler.reconcileLocationRecent(
            day: LinkedDeviceIngestViewMapper.dayString(for: Date())
        )
        // A newer read (a delivery, or a connection change) cancelled this one: its answer is
        // stale, and writing it would show a failure the newer read doesn't have.
        guard !Task.isCancelled else { return }
        self.recentResult = result
    }
}

private struct LocationEnrollmentContent: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var coordinator: LocationEnrollmentCoordinator

    private let presentation: LocationEnrollmentPresentation

    init(manager: LocationManager, isJournalPaired: Bool) {
        self._coordinator = State(initialValue: LocationEnrollmentCoordinator(manager: manager))
        self.presentation = LocationEnrollmentPresentation.current(isJournalPaired: isJournalPaired)
    }

    var body: some View {
        @Bindable var coordinator = self.coordinator

        VStack(alignment: .leading, spacing: 16) {
            self.valueBlock

            SourceDetailBlock(title: self.presentation.tierDialHeader) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(self.presentation.tierDialSubhead)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    ForEach(LocationTier.allCases, id: \.self) { tier in
                        self.tierOption(tier)
                    }

                    Text(self.presentation.batteryHonesty)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Button(self.presentation.turnOnLocation) {
                        Task {
                            await self.coordinator.confirm()
                        }
                    }
                    .buttonStyle(BrandProminentButtonStyle())
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityHint(AppStrings.ios_location_body2())
                    .accessibilityIdentifier("location.enrollment.turnOn")
                }
            }
        }
    }
}

private extension LocationEnrollmentContent {
    var valueBlock: some View {
        Text(self.presentation.preEnrollmentValue)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
    }

    func tierOption(_ tier: LocationTier) -> some View {
        let isSelected = self.coordinator.selectedTier == tier
        // Side by side, the name and its badge each break in the middle of a word at these sizes.
        let nameAndBadge = self.dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 8))
        return Button {
            self.coordinator.selectTier(tier)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(isSelected ? Color.solOrange : .secondary)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 5) {
                    nameAndBadge {
                        Text(tier.label)
                            .font(.headline)

                        if tier == .balanced {
                            Text(LocationVocabulary.balancedDefaultBadge)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.orangeInk)
                        }
                    }

                    Text(tier.body)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color.deckSurfaceRaised, in: ShellMetrics.cardShape)
            .overlay {
                ConcentricRectangle()
                    .stroke(isSelected ? Color.solOrange : Color(.separator), lineWidth: isSelected ? 2 : 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(tier == .light ? AppStrings.ios_location_tieroption() : tier == .balanced ? AppStrings.ios_location_tieroption2_native() : AppStrings.ios_location_choosesthecompletepicturefor())
    }
}
