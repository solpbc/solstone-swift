// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum GarminWatchDeadEnd: Equatable, Sendable {
    case connectMissing
    case bluetoothDenied
    case bluetoothRestricted
    case bluetoothOff
    case notPaired
    case appMissing
    case watchTooOld
    case phoneTooOld
    case linkStalled
    case reconnectingLink
    case watchFull
    case unpairedJournal
    case awaitingFirstCheckIn
    case quiet
}

nonisolated enum GarminWatchActionKind: Equatable, Sendable {
    case getConnect
    case openSettings
    case chooseWatch
    case openStore
    case retryLink
}

nonisolated struct GarminWatchPageState: Equatable, Sendable {
    static let staleContactThresholdSeconds: TimeInterval = 24 * 60 * 60
    /// A held slab averages about 9,050 bytes of 16 kHz Opus at about 3,700 bytes a second.
    static let bytesPerSlab = 9_050
    static let bytesPerSecond = 3_700

    let deviceName: String?
    let deadEnd: GarminWatchDeadEnd?
    let hasPairedDevice: Bool
    let hasRecentContact: Bool
    let isConnected: Bool
    let symbolName: String
    let headline: String
    let usesAttentionTint: Bool
    let notice: String?
    let actionLabel: String?
    let actionKind: GarminWatchActionKind?
    let lastContactText: String
    let heldOnWatchText: String?
    let waitingOnPhoneCount: Int
    let hopLine: String
    let startOnWatchLine: String

    static func evaluate(
        contact: GarminWatchContactRecord,
        isConnectMobileInstalled: Bool,
        bluetoothState: GarminBluetoothState,
        connectionStatus: GarminConnectionStatus,
        watchAppStatus: GarminInstalledAppStatus,
        isLinkStalled: Bool,
        isRetryingStalledLink: Bool = false,
        isJournalPaired: Bool,
        waitingOnPhoneCount: Int,
        now: Date
    ) -> GarminWatchPageState {
        let stale: Bool
        if let lastContact = contact.lastContactAt {
            let age = now.timeIntervalSince(lastContact)
            stale = age > Self.staleContactThresholdSeconds
        } else {
            stale = false
        }

        let deadEnd = Self.deadEnd(
            contact: contact,
            isConnectMobileInstalled: isConnectMobileInstalled,
            bluetoothState: bluetoothState,
            connectionStatus: connectionStatus,
            watchAppStatus: watchAppStatus,
            isLinkStalled: isLinkStalled,
            isRetryingStalledLink: isRetryingStalledLink,
            isJournalPaired: isJournalPaired,
            stale: stale
        )

        let (notice, actionLabel, actionKind): (String?, String?, GarminWatchActionKind?) = switch deadEnd {
        case .connectMissing:
            (AppStrings.ios_source_garmin_connectmissing(), AppStrings.ios_source_garmin_getconnect(), .getConnect)
        case .bluetoothDenied:
            (AppStrings.ios_source_garmin_bluetoothdenied(), AppStrings.ios_source_garmin_opensettings(), .openSettings)
        case .bluetoothRestricted:
            (AppStrings.ios_source_garmin_bluetoothrestricted(), nil, nil)
        case .bluetoothOff:
            (AppStrings.ios_source_garmin_bluetoothoff(), nil, nil)
        case .notPaired:
            (AppStrings.ios_source_garmin_notpaired(), AppStrings.ios_source_garmin_choosewatch(), .chooseWatch)
        case .appMissing:
            (AppStrings.ios_source_garmin_appmissing(), AppStrings.ios_source_garmin_openstore(), .openStore)
        case .watchTooOld:
            (AppStrings.ios_source_garmin_watchtooold(), AppStrings.ios_source_garmin_openstore(), .openStore)
        case .phoneTooOld:
            (AppStrings.ios_source_garmin_phonetooold(), nil, nil)
        case .linkStalled:
            (AppStrings.ios_source_garmin_linkstalled(), AppStrings.ios_migration_offline_action(), .retryLink)
        case .reconnectingLink:
            (nil, nil, nil)
        case .watchFull:
            (AppStrings.ios_source_garmin_watchfull(), nil, nil)
        case .unpairedJournal:
            (AppStrings.ios_source_garmin_unpairedjournal(), nil, nil)
        case .awaitingFirstCheckIn:
            (AppStrings.ios_source_garmin_awaitingfirstcheckin(), nil, nil)
        case .quiet:
            (AppStrings.ios_source_garmin_norecent(), nil, nil)
        case nil:
            (nil, nil, nil)
        }

        let hasPairedDevice = contact.device != nil
        let usesAttentionTint: Bool = switch deadEnd {
        case .connectMissing, .bluetoothDenied, .bluetoothRestricted:
            hasPairedDevice
        case .appMissing, .watchTooOld, .phoneTooOld, .linkStalled, .watchFull:
            true
        case .bluetoothOff, .notPaired, .reconnectingLink, .unpairedJournal, .awaitingFirstCheckIn, .quiet, nil:
            false
        }

        let hasRecentContact = contact.lastContactAt != nil && !stale

        let symbolName: String
        let headline: String
        if usesAttentionTint {
            symbolName = "exclamationmark.triangle"
            headline = AppStrings.ios_source_garmin_tile_attention()
        } else if deadEnd == .reconnectingLink {
            symbolName = "arrow.triangle.2.circlepath"
            headline = SourceVocabulary.sourceStateCheckingLabel
        } else if deadEnd == .bluetoothOff {
            symbolName = "antenna.radiowaves.left.and.right.slash"
            headline = AppStrings.ios_source_garmin_status_bluetoothoff()
        } else if deadEnd == .notPaired || (!hasPairedDevice && (deadEnd == .connectMissing || deadEnd == .bluetoothDenied || deadEnd == .bluetoothRestricted)) {
            symbolName = "applewatch"
            headline = SourceVocabulary.sourceStateReadyToSetUpLabel
        } else if deadEnd == .awaitingFirstCheckIn || (deadEnd == .unpairedJournal && contact.lastContactAt == nil) {
            symbolName = "clock"
            headline = AppStrings.ios_source_garmin_status_waiting()
        } else if deadEnd == .unpairedJournal && stale {
            symbolName = "moon.zzz"
            headline = AppStrings.ios_source_garmin_status_quiet()
        } else if connectionStatus == .ready {
            symbolName = "checkmark.circle"
            headline = AppStrings.ios_source_garmin_status_linked()
        } else {
            symbolName = "moon.zzz"
            headline = AppStrings.ios_source_garmin_status_quiet()
        }

        let heldOnWatchText: String? = contact.waitingSlabs.flatMap { slabs in
            guard slabs > 0 else { return nil }
            let minutes = max(1, (slabs * Self.bytesPerSlab / Self.bytesPerSecond + 59) / 60)
            return AppStrings.ios_source_garmin_heldminutes(minutes, String(minutes))
        }

        let lastContactText: String = {
            guard let at = contact.lastContactAt else {
                return AppStrings.ios_source_garmin_notyet()
            }
            let age = max(0, now.timeIntervalSince(at))
            if age < 60 {
                return AppStrings.ios_source_garmin_justnow()
            }
            return WatchPipelineReducer.relativeText(secondsAgo: age)
        }()

        return GarminWatchPageState(
            deviceName: contact.device?.friendlyName ?? contact.device?.modelName,
            deadEnd: deadEnd,
            hasPairedDevice: hasPairedDevice,
            hasRecentContact: hasRecentContact,
            isConnected: connectionStatus == .ready,
            symbolName: symbolName,
            headline: headline,
            usesAttentionTint: usesAttentionTint,
            notice: notice,
            actionLabel: actionLabel,
            actionKind: actionKind,
            lastContactText: lastContactText,
            heldOnWatchText: heldOnWatchText,
            waitingOnPhoneCount: waitingOnPhoneCount,
            hopLine: AppStrings.ios_source_garmin_hop(),
            startOnWatchLine: AppStrings.ios_source_garmin_startonwatch()
        )
    }

    static func deadEnd(
        contact: GarminWatchContactRecord,
        isConnectMobileInstalled: Bool,
        bluetoothState: GarminBluetoothState,
        connectionStatus: GarminConnectionStatus,
        watchAppStatus: GarminInstalledAppStatus,
        isLinkStalled: Bool,
        isRetryingStalledLink: Bool = false,
        isJournalPaired: Bool,
        stale: Bool
    ) -> GarminWatchDeadEnd? {
        if !isConnectMobileInstalled && contact.device == nil {
            return .connectMissing
        }
        if bluetoothState == .unauthorized {
            return .bluetoothDenied
        }
        if bluetoothState == .restricted {
            return .bluetoothRestricted
        }
        if bluetoothState == .poweredOff || connectionStatus == .bluetoothNotReady {
            return .bluetoothOff
        }
        if contact.device == nil || connectionStatus == .invalidDevice || connectionStatus == .notFound {
            return isConnectMobileInstalled ? .notPaired : .connectMissing
        }
        if watchAppStatus == .notInstalled {
            return .appMissing
        }
        if let proto = contact.watchProtoVersion {
            if proto < GarminSlv3Protocol.protoVersion {
                return .watchTooOld
            }
            if proto > GarminSlv3Protocol.protoVersion {
                return .phoneTooOld
            }
        }
        if isLinkStalled {
            return .linkStalled
        }
        if isRetryingStalledLink {
            return .reconnectingLink
        }
        if contact.storageFull {
            return .watchFull
        }
        if !isJournalPaired {
            return .unpairedJournal
        }
        if contact.lastContactAt == nil {
            return .awaitingFirstCheckIn
        }
        if stale {
            return .quiet
        }
        return nil
    }

    static func sourceModel(
        pageState: GarminWatchPageState,
        isJournalPaired: Bool
    ) -> Source {
        let state: SourceState
        let attention: SourceAttention?
        let subtext: String

        switch pageState.deadEnd {
        case .connectMissing, .bluetoothDenied, .bluetoothRestricted:
            if pageState.hasPairedDevice {
                state = .needsAttention
                attention = pageState.notice.map { SourceAttention(message: $0) }
                subtext = pageState.notice ?? AppStrings.ios_source_garmin_tile_attention()
            } else {
                state = .readyToSetUp
                attention = nil
                subtext = AppStrings.ios_source_garmin_tile_setup()
            }
        case .bluetoothOff:
            state = .off
            attention = nil
            subtext = pageState.headline
        case .appMissing, .watchTooOld, .phoneTooOld, .linkStalled, .watchFull:
            state = .needsAttention
            attention = pageState.notice.map { SourceAttention(message: $0) }
            subtext = pageState.notice ?? AppStrings.ios_source_garmin_tile_attention()
        case .reconnectingLink:
            state = .checking
            attention = nil
            subtext = pageState.headline
        case .unpairedJournal:
            state = (pageState.hasRecentContact && pageState.isConnected) ? .active : .off
            attention = nil
            subtext = pageState.notice ?? AppStrings.ios_source_garmin_tile_ready()
        case .notPaired:
            state = .readyToSetUp
            attention = nil
            subtext = AppStrings.ios_source_garmin_tile_setup()
        case .awaitingFirstCheckIn:
            state = .off
            attention = nil
            subtext = AppStrings.ios_source_garmin_status_waiting()
        case .quiet:
            state = .off
            attention = nil
            subtext = pageState.headline
        case nil:
            state = .active
            attention = nil
            subtext = AppStrings.ios_source_garmin_tile_ready()
        }

        return Source(
            id: "watch",
            displayName: SourceVocabulary.watchSourceDisplayName,
            kind: .watch,
            state: state,
            isJournalPaired: isJournalPaired,
            activeSubtext: AppStrings.ios_source_garmin_tile_ready(),
            subtextOverride: subtext,
            attention: attention,
            pendingStatus: .nonePending,
            showsSubtext: true
        )
    }
}
