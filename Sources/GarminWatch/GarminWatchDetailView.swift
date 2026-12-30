#if os(iOS)
// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

struct GarminWatchDetailView: View {
    @Environment(AppConfig.self) private var appConfig
    @Environment(GarminWatchManager.self) private var garminManager
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder
    @State private var now = Date()

    var body: some View {
        let pageState = GarminWatchPageState.evaluate(
            contact: self.garminManager.contact,
            isConnectMobileInstalled: self.garminManager.isConnectMobileInstalled,
            bluetoothState: self.garminManager.bluetoothState,
            connectionStatus: self.garminManager.connectionStatus,
            watchAppStatus: self.garminManager.watchAppStatus,
            isLinkStalled: self.garminManager.isLinkStalled,
            isRetryingStalledLink: self.garminManager.isRetryingStalledLink,
            isJournalPaired: self.appConfig.isPaired,
            waitingOnPhoneCount: self.watchUploaderHolder.pendingCount,
            now: self.now
        )

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SourceDetailBlock(title: pageState.deviceName ?? AppStrings.ios_source_garmin_deviceheader()) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: pageState.symbolName)
                                .foregroundStyle(pageState.usesAttentionTint ? Color.solOrange : Color.primary)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(pageState.headline)
                                    .font(.headline)
                                    .foregroundStyle(pageState.usesAttentionTint ? Color.orangeInk : Color.primary)
                                if let notice = pageState.notice {
                                    Text(notice)
                                        .font(.subheadline)
                                        .foregroundStyle(pageState.usesAttentionTint ? Color.orangeInk : Color.secondary)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("garminWatch.statusBlock")

                        if let actionLabel = pageState.actionLabel, let actionKind = pageState.actionKind {
                            Button {
                                self.performAction(actionKind)
                            } label: {
                                Text(actionLabel)
                            }
                            .buttonStyle(BrandProminentButtonStyle())
                            .accessibilityIdentifier("garminWatch.primaryAction")
                        }

                        Text(pageState.startOnWatchLine)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        VStack(alignment: .leading, spacing: 8) {
                            LabeledContent(AppStrings.ios_source_garmin_lastcontact(), value: pageState.lastContactText)
                            if let held = pageState.heldOnWatchText {
                                LabeledContent(AppStrings.ios_source_garmin_heldonwatch(), value: held)
                            }
                            if pageState.waitingOnPhoneCount > 0 {
                                LabeledContent(
                                    AppStrings.ios_source_garmin_waitingonphone(),
                                    value: String(pageState.waitingOnPhoneCount)
                                )
                            }
                        }
                        .font(.subheadline)

                        if pageState.deadEnd != .unpairedJournal,
                           pageState.deadEnd != .bluetoothDenied,
                           pageState.deadEnd != .bluetoothRestricted,
                           pageState.deadEnd != .bluetoothOff
                        {
                            Text(pageState.hopLine)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("garminWatch.hopLine")
                        }

                        if self.garminManager.contact.device != nil, pageState.actionKind != .chooseWatch {
                            Button {
                                self.garminManager.requestDeviceSelection()
                            } label: {
                                Text(AppStrings.ios_source_garmin_changewatch())
                            }
                            .font(.subheadline)
                            .frame(minHeight: 44, alignment: .leading)
                            .accessibilityIdentifier("garminWatch.switchWatch")
                        }
                    }
                }

                SourceIntakeFacts(source: .watch)

                GarminKeptGlowDetails()
            }
            .paneColumn()
            .padding()
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(SourceVocabulary.watchSourceDisplayName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            self.garminManager.refreshStatusIfActivated()
        }
        .refreshPeriodicallyWhileActive { self.now = Date() }
    }

    private func performAction(_ kind: GarminWatchActionKind) {
        switch kind {
        case .getConnect:
            self.garminManager.openAppStoreForConnectMobile()
        case .openSettings:
            self.garminManager.openBluetoothSettings()
        case .chooseWatch:
            self.garminManager.requestDeviceSelection()
        case .openStore:
            self.garminManager.openConnectIQStore()
        case .retryLink:
            self.garminManager.retryStalledLink()
        }
    }
}

/// What is kept of a Garmin watch's glows and can't go to the journal, or not yet. Shows nothing when there is none.
struct GarminKeptGlowDetails: View {
    @Environment(GarminWatchManager.self) private var garminManager: GarminWatchManager?
    @State private var pieceToDrop: GarminGlowSpool.Piece?

    var body: some View {
        if let garminManager, !garminManager.keptGlow.pieces.isEmpty {
            DisclosureGroup(SourceVocabulary.watchTechnicalDetailTitle) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(garminManager.keptGlow.pieces) { piece in
                        LabeledContent(piece.date.formatted(date: .abbreviated, time: .shortened).latinDigits) {
                            HStack(spacing: 12) {
                                Text(Int64(piece.bytes).formatted(.byteCount(style: .file)).latinDigits)
                                if piece.isDamaged {
                                    Button(SourceVocabulary.drop, role: .destructive) { self.pieceToDrop = piece }
                                        .frame(minHeight: 44)
                                        .accessibilityIdentifier("garminWatch.glowPiece.drop")
                                }
                            }
                        }
                    }
                }
            }
            .font(.subheadline)
            .accessibilityIdentifier("garminWatch.technicalDetails")
            .confirmationDialog(
                SourceVocabulary.onThisPhoneDropConfirmTitle,
                isPresented: Binding { self.pieceToDrop != nil } set: { if !$0 { self.pieceToDrop = nil } },
                titleVisibility: .visible,
                presenting: self.pieceToDrop
            ) { piece in
                Button(SourceVocabulary.drop, role: .destructive) {
                    Task { await garminManager.deleteGlowPiece(piece) }
                }
                .accessibilityIdentifier("garminWatch.glowPiece.drop.confirm")

                Button(SourceVocabulary.cancel, role: .cancel) {}
            } message: { _ in
                Text(SourceVocabulary.onThisPhoneDropConfirmMessage(sendState: .needsAttention))
            }
        }
    }
}
#endif
