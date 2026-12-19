// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

/// Ticks once per second aligned to `sessionStart` only while the scene is active,
/// stopping completely when backgrounded or inactive.
nonisolated struct ObserverElapsedSchedule: TimelineSchedule {
    let sessionStart: Date
    let sceneActive: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
        guard self.sceneActive else {
            return AnySequence([startDate])
        }
        return AnySequence(
            PeriodicTimelineSchedule(from: self.sessionStart, by: 1.0)
                .entries(from: startDate, mode: mode)
        )
    }
    nonisolated static func formattedElapsed(since startedAt: Date, at now: Date) -> String {
        let totalSeconds = max(0, Int(now.timeIntervalSince(startedAt)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

struct SourceDetailView: View {
    @Environment(AppConfig.self) private var appConfig
    @Environment(ObserverManager.self) private var observerManager
    @Environment(MobileSegmentTransferHolder.self) private var mobileSegmentTransferHolder
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(ObserverSourcePauseState.self) private var observerSourcePauseState
    @AppStorage(AudioStorageKey.enrolled) private var audioEnrolled = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var manifestResult: ObserverManifestResult?
    @State private var manifestPort: Int?
    @State private var hasOlderAudio = false
    @State private var isPulsing = false
    @ScaledMetric(relativeTo: .headline) private var listenButtonSize: CGFloat = 120

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if self.audioEnrolled {
                    self.enrolledContent
                } else {
                    AudioEnrollmentContent()
                }
                HeldAudioCopyView(holder: self.mobileSegmentTransferHolder, available: self.hasOlderAudio)
                SourceIntakeFacts(source: .audio)
            }
            .frame(maxWidth: self.horizontalSizeClass == .regular ? 560 : .infinity, alignment: .leading)
            .padding(ShellMetrics.screenMargin)
            .frame(maxWidth: .infinity)
        }
        .background(Color.deckGround.ignoresSafeArea())
        .navigationTitle(AppStrings.ios_app_audio())
        .navigationBarTitleDisplayMode(.inline)
        .task(id: self.mobileSegmentTransferHolder.mirror.applyCount) {
            let available = await self.mobileSegmentTransferHolder.transferEngine.hasHeldPhoneAudio()
            if !Task.isCancelled { self.hasOlderAudio = available }
        }
        .task(id: self.recentKey) {
            await self.loadManifest()
        }
        .onAppear {
            self.isPulsing = self.isActiveState
        }
        .onChange(of: self.isActiveState) { _, isActive in
            self.isPulsing = isActive
        }
    }
}

private extension SourceDetailView {
    @ViewBuilder
    var enrolledContent: some View {
        SourceDetailBlock(title: AppStrings.ios_app_state()) {
            VStack(alignment: .leading, spacing: 12) {
                SourceDetailVerdictLine(state: self.currentSourceState)
                SourceDetailReasonLine(message: self.errorMessage)
                if self.observerManager.state == .error(.diskFull) {
                    Text(AppStrings.ios_observer_diskfull_guidance())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("source.diskFullGuidance")
                }
                SourceFaultActionControl(
                    action: observerSourceFault(self.observerManager.state).map(sourceFaultAction) ?? .none,
                    title: SourceVocabulary.openSettings,
                    hint: AppStrings.ios_app_enrolledcontent(),
                    perform: {
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                    }
                )
                self.stateBlock
            }
        }

        SourceDetailBlock(title: SourceVocabulary.whatItAddsTitle) {
            Text(SourceVocabulary.whatItAdds)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }

        SourceDetailBlock(title: AppStrings.ios_app_recent()) {
            self.recentBlock
        }

        if !self.hasOlderAudio || self.mobileSegmentTransferHolder.primaryPendingCount(for: .audio) > 0 {
            SourceDetailBlock(title: AppStrings.ios_app_screencastdeliverytitle()) {
                self.deliveryBlock
            }
        }

    }

    var currentPresentation: AudioOwnerPresentation {
        audioOwnerPresentation(
            observerState: self.observerManager.state,
            ownerPaused: self.observerSourcePauseState.isPaused,
            enrolled: self.observerManager.isEnrolled,
            microphoneTaken: self.observerManager.microphoneTakenPause
        )
    }

    var currentSourceState: SourceState {
        self.currentPresentation.sourceState
    }

    @ViewBuilder
    var stateBlock: some View {
        VStack(spacing: 16) {
            // The verdict line above already says "on"; the timer below carries the live dot.
            Button {
                Task {
                    await self.handleListenTap()
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(self.buttonFill)
                        .overlay {
                            Circle()
                                .stroke(self.buttonStroke, lineWidth: self.buttonStroke == .clear ? 0 : 3)
                        }
                        .scaleEffect(self.isActiveState && self.isPulsing ? 1.05 : 1)
                        .animation(self.isActiveState ? .easeInOut(duration: 1).repeatForever(autoreverses: true) : .default, value: self.isPulsing)

                    if self.isLoadingState {
                        ProgressView()
                            .tint(.white)
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: self.buttonSymbol)
                                .font(.system(size: 34, weight: .semibold))
                            Text(self.buttonLabel)
                                .font(.custom("Comfortaa-Bold", size: 18, relativeTo: .headline))
                        }
                        .foregroundStyle(self.buttonForeground)
                    }
                }
                .frame(width: self.listenButtonSize, height: self.listenButtonSize)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(self.buttonLabel)
            .accessibilityIdentifier("source.listen")
            .disabled(self.observerManager.state == .stopping)

            if self.currentPresentation.showsLiveElapsed,
               case .active(let session) = self.observerManager.state
            {
                TimelineView(ObserverElapsedSchedule(
                    sessionStart: session.startedAt,
                    sceneActive: self.scenePhase == .active
                )) { context in
                    let elapsedText = ObserverElapsedSchedule.formattedElapsed(since: session.startedAt, at: context.date)
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color("Listening/Dot"))
                            .frame(width: 8, height: 8)
                        Text(SourceDetailPresentation.elapsedLine(formatted: elapsedText))
                            .font(.custom("Comfortaa-Bold", size: 16, relativeTo: .callout))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(SourceDetailPresentation.elapsedAccessibilityLabel(formatted: elapsedText))
                    .accessibilityIdentifier("source.listening")
                }
            }



            Button(self.pauseButtonLabel) {
                Task {
                    await self.handlePauseResumeTap()
                }
            }
            .buttonStyle(BrandQuietButtonStyle())
            .disabled(self.pauseButtonDisabled)
        }
        .frame(maxWidth: .infinity)
    }

    var recentBlock: some View {
        ObserverManifestRecentList(result: self.manifestResult, isJournalPaired: self.appConfig.isPaired)
    }

    var deliveryBlock: some View {
        let pending = self.mobileSegmentTransferHolder.primaryPendingCount(for: .audio)
        let presentation = AudioDetailPresentation.deliverySummary(pending: pending)

        return Text(presentation.line)
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    var isLoadingState: Bool {
        switch self.observerManager.state {
        case .starting, .stopping:
            true
        case .idle, .active, .microphoneTaken, .error:
            false
        }
    }

    var isActiveState: Bool {
        switch self.observerManager.state {
        case .active:
            true
        case .idle, .starting, .stopping, .microphoneTaken, .error:
            false
        }
    }

    var buttonFill: Color {
        switch self.observerManager.state {
        case .error:
            Color.deckSurface
        case .idle, .starting, .active, .stopping, .microphoneTaken:
            Color.solOrange
        }
    }

    var buttonStroke: Color {
        switch self.observerManager.state {
        case .error:
            .red
        case .idle, .starting, .active, .stopping, .microphoneTaken:
            .clear
        }
    }

    var buttonForeground: Color {
        switch self.observerManager.state {
        case .error:
            .red
        case .idle, .starting, .active, .stopping, .microphoneTaken:
            .white
        }
    }

    var buttonSymbol: String {
        switch self.observerManager.state {
        case .active:
            "stop.fill"
        case .idle, .starting, .stopping, .microphoneTaken, .error:
            "ear"
        }
    }

    var buttonLabel: String {
        switch audioListenButtonKind(self.observerManager.state) {
        case .start:
            AppStrings.ios_app_start()
        case .stop:
            AppStrings.ios_app_stop()
        case .retry:
            AppStrings.ios_app_buttonlabel()
        }
    }

    var pauseButtonLabel: String {
        self.currentPresentation.pauseReadsResume ? AppStrings.ios_photolibrary_resume() : AppStrings.ios_photolibrary_pause()
    }

    var pauseButtonDisabled: Bool {
        switch self.currentSourceState {
        case .active, .paused:
            !self.currentPresentation.pauseEnabled || self.observerManager.state == .stopping
        case .off, .enrolling, .readyToSetUp, .checking, .needsAttention:
            true
        }
    }

    var errorMessage: String? {
        if let detailLine = self.currentPresentation.detailLine {
            return detailLine
        }
        guard case .error(let error) = self.observerManager.state else { return nil }
        return error.message
    }

    func handleListenTap() async {
        switch self.observerManager.state {
        case .idle, .error, .microphoneTaken:
            self.observerSourcePauseState.isPaused = false
            _ = await self.observerManager.startSession(mode: .meeting)
        case .starting, .active:
            self.observerSourcePauseState.isPaused = false
            _ = await self.observerManager.stopSession()
        case .stopping:
            break
        }
    }

    func handlePauseResumeTap() async {
        guard self.currentPresentation.pauseEnabled else { return }
        if self.currentPresentation.pauseReadsResume {
            self.observerSourcePauseState.isPaused = false
            _ = await self.observerManager.startSession(mode: .meeting)
        } else {
            _ = await self.observerManager.stopSession()
            self.observerSourcePauseState.isPaused = true
        }
    }

    var recentKey: LinkedDeviceIngestRecentKey {
        LinkedDeviceIngestRecentKey(
            port: self.tunnelManager.activeConnection?.port,
            deliveredCount: self.mobileSegmentTransferHolder.deliveredCount
        )
    }

    func loadManifest() async {
        // A delivery refreshes the list in place; only a new connection starts over with a spinner.
        let port = self.tunnelManager.activeConnection?.port
        if port != self.manifestPort {
            self.manifestResult = nil
        }
        self.manifestPort = port
        let tunnelManager = self.tunnelManager
        let reconciler = LinkedDeviceIngestReconciler(activeLocalPort: { tunnelManager.activeConnection?.port })
        let result = await reconciler.reconcileObserverManifest(
            day: LinkedDeviceIngestViewMapper.dayString(for: Date()),
            fileName: ObserverAudioTransferEnqueuer.audioPart().filename
        )
        // A newer read (a delivery, or a connection change) cancelled this one: its answer is
        // stale, and writing it would show a failure the newer read doesn't have.
        guard !Task.isCancelled else { return }
        self.manifestResult = result
    }
}

private struct AudioEnrollmentContent: View {
    @Environment(AppConfig.self) private var appConfig
    @Environment(ObserverManager.self) private var observerManager
    @Environment(ObserverSourcePauseState.self) private var observerSourcePauseState
    @State private var isStarting = false

    private var presentation: AudioEnrollmentPresentation {
        AudioEnrollmentPresentation.current(isJournalPaired: self.appConfig.isPaired)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            self.valueBlock

            // The label carries the width, not the styled button: a frame on the
            // button expands its hit area while the bordered background stays sized to
            // its text, which is what left this action floating mid-screen.
            Button {
                Task {
                    await self.confirm()
                }
            } label: {
                Text(self.presentation.turnOnAudio)
                    .font(ShellFont.tileName)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(BrandProminentButtonStyle())
            .controlSize(.large)
            .disabled(self.isStarting)
            .accessibilityHint(AppStrings.ios_app_body3())

            if let errorMessage = self.errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if self.observerManager.state == .error(.permissionDenied) {
                        Button(AppStrings.ios_home_opensettings()) {
                            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                        }
                        .buttonStyle(BrandProminentButtonStyle())
                        .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
        }
    }
}

private extension AudioEnrollmentContent {
    var valueBlock: some View {
        Text(self.presentation.preEnrollmentValue)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
            }
            .accessibilityIdentifier("audioEnrollment.value")
    }

    private var audioPresentation: AudioOwnerPresentation {
        audioOwnerPresentation(
            observerState: self.observerManager.state,
            ownerPaused: self.observerSourcePauseState.isPaused,
            enrolled: self.observerManager.isEnrolled,
            microphoneTaken: self.observerManager.microphoneTakenPause
        )
    }

    var errorMessage: String? {
        if let firstUseLine = self.audioPresentation.firstUseLine {
            return firstUseLine
        }
        guard case .error(let error) = self.observerManager.state else { return nil }
        return error.message
    }

    func confirm() async {
        guard !self.isStarting else { return }
        self.isStarting = true
        defer { self.isStarting = false }

        self.observerSourcePauseState.isPaused = false
        _ = await self.observerManager.startSession(mode: .meeting)
    }
}

/// A capture source's recent list, read from the journal: audio and screen share it.
struct ObserverManifestRecentList: View {
    let result: ObserverManifestResult?
    let isJournalPaired: Bool

    var body: some View {
        switch self.result {
        case .none:
            ProgressView()
        case .loaded(let items):
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.headline)
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.deckSurface, in: ShellMetrics.cardShape)
                .accessibilityElement(children: .combine)
            }
        case .loadedEmpty:
            Text(SourceVocabulary.recentEmpty)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        case .unavailable:
            Text(SourceVocabulary.recentUnavailable(isJournalPaired: self.isJournalPaired))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        case .failed:
            Text(SourceVocabulary.recentFailed)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}
