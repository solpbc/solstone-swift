// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated func makeAudioSource(
    state: SourceState,
    attention: SourceAttention?,
    isJournalPaired: Bool,
    subtextOverride: String? = nil
) -> Source {
    Source(
        id: "audio",
        displayName: AppStrings.ios_app_audio(),
        kind: .observer,
        state: state,
        isJournalPaired: isJournalPaired,
        activeSubtext: SourceVocabulary.observerActiveSubtext,
        subtextOverride: subtextOverride,
        attention: attention,
        pendingStatus: .nonePending
    )
}

nonisolated func makeLocationSource(
    state: SourceState,
    attention: SourceAttention?,
    isJournalPaired: Bool,
    subtextOverride: String?
) -> Source {
    Source(
        id: "location",
        displayName: LocationVocabulary.sourceDisplayName,
        kind: .location,
        state: state,
        isJournalPaired: isJournalPaired,
        activeSubtext: LocationVocabulary.activeSubtext(isJournalPaired: isJournalPaired),
        subtextOverride: subtextOverride,
        attention: attention,
        pendingStatus: .nonePending
    )
}

nonisolated func makeScreencastSource(
    managerState: ScreencastManager.State,
    isJournalPaired: Bool,
    enrolled: Bool,
    systemEndedAt: Date? = nil,
    now: Date = Date()
) -> Source {
    screencastSourcePresentation(
        managerState: managerState,
        isJournalPaired: isJournalPaired,
        enrolled: enrolled,
        systemEndedAt: systemEndedAt,
        now: now
    )
}

// Moved from Sources/SourcesView.swift. Signature unchanged so
// SourcesViewRowBuilderTests / WatchActivationRepublishGrepTests keep
// calling watchSourceModel(from:isJournalPaired:).
nonisolated func watchSourceModel(from lane: PhoneWatchSourceLane, isJournalPaired: Bool) -> Source? {
    guard lane != .unsupported else {
        return nil
    }
    let presentation = phoneWatchSourcePresentation(lane: lane)
    return Source(
        id: "watch",
        displayName: SourceVocabulary.watchSourceDisplayName,
        kind: .watch,
        state: presentation.state,
        isJournalPaired: isJournalPaired,
        activeSubtext: SourceVocabulary.watchListeningSubtext,
        subtextOverride: presentation.subtext,
        attention: presentation.attention,
        pendingStatus: .nonePending,
        showsSubtext: presentation.subtext != nil
    )
}
// watchSourceModel-end

nonisolated struct HomeSourceBundle: Equatable, Sendable {
    var audio: Source
    var location: Source
    var screencast: Source
    var watch: Source?
}

@MainActor
func effectiveWatchSourceModel(
    watchLane: PhoneWatchSourceLane,
    appleWatchPaired: Bool,
    garminManager: GarminWatchManager?,
    isJournalPaired: Bool,
    waitingOnPhoneCount: Int = 0,
    now: Date = Date()
) -> Source? {
    if !appleWatchPaired, let garmin = garminManager, garmin.isActivated {
        let pageState = GarminWatchPageState.evaluate(
            contact: garmin.contact,
            isConnectMobileInstalled: garmin.isConnectMobileInstalled,
            bluetoothState: garmin.bluetoothState,
            connectionStatus: garmin.connectionStatus,
            watchAppStatus: garmin.watchAppStatus,
            isLinkStalled: garmin.isLinkStalled,
            isRetryingStalledLink: garmin.isRetryingStalledLink,
            isJournalPaired: isJournalPaired,
            waitingOnPhoneCount: waitingOnPhoneCount,
            now: now
        )
        return GarminWatchPageState.sourceModel(pageState: pageState, isJournalPaired: isJournalPaired)
    }
    return watchSourceModel(from: watchLane, isJournalPaired: isJournalPaired)
}

@MainActor
func makeHomeSourceBundle(
    isJournalPaired: Bool,
    observerManager: ObserverManager,
    observerSourcePauseState: ObserverSourcePauseState,
    locationManager: LocationManager,
    screencastManager: ScreencastManager,
    watchLane: PhoneWatchSourceLane,
    watchOverride: Source? = nil
) -> HomeSourceBundle {
    let presentation = audioOwnerPresentation(
        observerState: observerManager.state,
        ownerPaused: observerSourcePauseState.isPaused,
        enrolled: observerManager.isEnrolled,
        microphoneTaken: observerManager.microphoneTakenPause
    )
    let audioAttention: SourceAttention? = {
        if case .error(let error) = observerManager.state {
            return SourceAttention(message: error.message)
        }
        return nil
    }()
    return HomeSourceBundle(
        audio: makeAudioSource(
            state: presentation.sourceState,
            attention: audioAttention,
            isJournalPaired: isJournalPaired,
            subtextOverride: presentation.tileLine
        ),
        location: makeLocationSource(
            state: locationManager.sourceState,
            attention: locationManager.sourceAttention,
            isJournalPaired: isJournalPaired,
            subtextOverride: locationManager.sourceAttentionLine
        ),
        screencast: makeScreencastSource(
            managerState: screencastManager.state,
            isJournalPaired: isJournalPaired,
            enrolled: screencastManager.isEnrolled,
            systemEndedAt: screencastManager.systemEndedAt
        ),
        watch: watchOverride ?? watchSourceModel(from: watchLane, isJournalPaired: isJournalPaired)
    )
}
