// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

struct AddMoreView: View {
    let onSelect: (SourceRoute) -> Void
    @Environment(AppConfig.self) private var appConfig
    @Environment(ObserverManager.self) private var observerManager
    @Environment(ObserverSourcePauseState.self) private var observerSourcePauseState
    @Environment(LocationManager.self) private var locationManager
    @Environment(ScreencastManager.self) private var screencastManager
    @Environment(CalendarSourceHandle.self) private var calendarSourceHandle: CalendarSourceHandle?
    @Environment(ObsidianTransferHolder.self) private var obsidianTransfer: ObsidianTransferHolder?
    @Environment(ObsidianSourceHandle.self) private var obsidianSourceHandle: ObsidianSourceHandle?
    @Environment(ScreenshotsSourceHandle.self) private var screenshotsSourceHandle: ScreenshotsSourceHandle?
    #if SOLSTONE_PHOTOS_LIBRARY
    @Environment(PhotosLibrarySourceHandle.self) private var photosSourceHandle: PhotosLibrarySourceHandle?
    #endif
    @Environment(FoldersSourceHandle.self) private var foldersSourceHandle: FoldersSourceHandle?
    @Environment(SafariSourceModel.self) private var safariSource: SafariSourceModel?
    @WatchPipelineInputReader private var watchPipelineInputs
    @Environment(WatchLink.self) private var watchLink
    @Environment(GarminWatchManager.self) private var garminWatchManager: GarminWatchManager?
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder: WatchUploaderHolder?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage(UserSettings.hiddenHomeSourceIDsKey) private var hiddenHomeSourceIDsData = Data()
    @State private var now = Date()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ShellMetrics.sectionGap) {
                // The two groups the surface exists to distinguish: what could join
                // home, then what is already there. The ordering was already correct
                // and unlabelled, so the list read as one undifferentiated column.
                self.section(SourceVocabulary.addMoreNotOnHome, rows: self.notOnHome)
                self.section(SourceVocabulary.addMoreAlreadyOnHome, rows: self.alreadyOnHome)
                Text(SourceVocabulary.addMoreFooter)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // No source list is ever complete; the last card names the door for
                // what isn't here yet — the same support site the help area links to.
                AddMoreSuggestionsCard()
            }
            .frame(maxWidth: self.horizontalSizeClass == .regular ? 560 : .infinity, alignment: .leading)
            .padding(ShellMetrics.screenMargin)
            .frame(maxWidth: .infinity)
        }
        .background(Color.deckGround.ignoresSafeArea())
        .navigationTitle(SourceVocabulary.addMoreTitle)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("shell.pane.addMore")
        .task {
            await refreshNowPeriodically { self.now = Date() }
        }
    }

    @ViewBuilder
    private func section(_ title: String, rows: [SourcesViewRow]) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: ShellMetrics.sectionSpacing) {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(nil)
                    .padding(.leading, 4)
                VStack(alignment: .leading, spacing: ShellMetrics.gutter) {
                    ForEach(rows) { row in
                        let choosing = row.source.kind == .obsidian && obsidianTransfer?.choosingVault == true
                        let count = row.source.offersRemoteSourceCard && !choosing ? appConfig.sharedSources.others(row.source.id).count : 0
                        SourceRowView(source: row.source, otherDeviceCount: count) {
                            self.onSelect(row.route)
                        }
                    }
                }
            }
        }
    }

    private var notOnHome: [SourcesViewRow] {
        let hidden = UserSettings.decodeHiddenHomeSourceIDs(self.hiddenHomeSourceIDsData)
        return self.rows.filter { !isHomeSourceVisible(id: $0.source.id, hiddenIDs: hidden) }
    }

    private var alreadyOnHome: [SourcesViewRow] {
        let hidden = UserSettings.decodeHiddenHomeSourceIDs(self.hiddenHomeSourceIDsData)
        return self.rows.filter { isHomeSourceVisible(id: $0.source.id, hiddenIDs: hidden) }
    }

    private var rows: [SourcesViewRow] {
        let watchLane = self.watchPipelineInputs.assembly(now: self.now).lane
        let waitingCount = (self.watchUploaderHolder?.pendingCount ?? 0) + (self.watchUploaderHolder?.failedCount ?? 0)
        let effectiveWatch = effectiveWatchSourceModel(
            watchLane: watchLane,
            appleWatchPaired: self.watchLink.isPaired,
            garminManager: self.garminWatchManager,
            isJournalPaired: self.appConfig.isPaired,
            waitingOnPhoneCount: waitingCount,
            now: self.now
        )
        let bundle = makeHomeSourceBundle(
            isJournalPaired: self.appConfig.isPaired,
            observerManager: self.observerManager,
            observerSourcePauseState: self.observerSourcePauseState,
            locationManager: self.locationManager,
            screencastManager: self.screencastManager,
            watchLane: watchLane,
            watchOverride: effectiveWatch
        )
        return SourcesViewRowBuilder.addMoreRows(
            audio: bundle.audio,
            location: bundle.location,
            screencast: bundle.screencast,
            watch: bundle.watch,
            calendar: self.calendarSourceHandle.map { makeCalendarSource($0.source, isJournalPaired: self.appConfig.isPaired) },
            safari: self.safariSource.map { safariSourceModel(snapshot: $0.snapshot, extensionOn: $0.extensionOn, isJournalPaired: self.appConfig.isPaired, hasLoaded: $0.hasLoaded) },
            obsidian: self.obsidianSourceHandle.map { makeObsidianSource($0.source, isJournalPaired: self.appConfig.isPaired) },
            screenshots: self.screenshotsSourceHandle.map { makeScreenshotsSource($0.source) },
            photos: self.photosRowSource,
            folders: self.foldersSourceHandle.map { makeFoldersSource($0.source) },
            hiddenIDs: UserSettings.decodeHiddenHomeSourceIDs(self.hiddenHomeSourceIDsData)
        )
    }

    private var photosRowSource: Source? {
        #if SOLSTONE_PHOTOS_LIBRARY
        return self.photosSourceHandle.map { makePhotosSource($0.source) }
        #else
        return nil
        #endif
    }
}

/// Matches `SourceRowView`'s card, with `arrow.up.right` in place of `chevron.right`
/// — this one leaves the app, so it gets the external-link glyph, not the in-app one.
private struct AddMoreSuggestionsCard: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        // Not `Link`: its label always renders in link-blue, which reads as a
        // system hyperlink dropped into a deck of cards rather than as one of them.
        Button {
            self.openURL(URL(string: "https://support.solstone.app")!)
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "lifepreserver")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.solOrangeAdaptive)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 28, height: 24, alignment: .center)

                VStack(alignment: .leading, spacing: 5) {
                    Text(SourceVocabulary.addMoreSuggestionsTitle)
                        .font(ShellFont.tileName)
                        .foregroundStyle(.primary)
                    Text(SourceVocabulary.addMoreSuggestionsBody)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(height: 24)
            }
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(ShellMetrics.cardShape)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppStrings.ios_frame_addmoreview_n148("\(SourceVocabulary.addMoreSuggestionsTitle)", "\(SourceVocabulary.addMoreSuggestionsBody)"))
        .accessibilityIdentifier("addMore.suggestions")
    }
}
