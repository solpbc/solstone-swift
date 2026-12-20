// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI
import UIKit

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
    @Environment(ShareImportStore.self) private var shareImportStore: ShareImportStore?
    @Environment(ForegroundDrainGate.self) private var foregroundDrainGate: ForegroundDrainGate?
    @Environment(ShareTransferHolder.self) private var shareTransferHolder: ShareTransferHolder?
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen: PendingJournalOpenState?
    @Environment(\.pushShellDestination) private var pushShellDestination
    @Environment(\.openJournalSetupAction) private var openJournalSetupAction
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var searchQuery = ""
    @State private var isPickingFiles = false
    @State private var intake: Intake = .idle
    @State private var now = Date()

    private enum Intake: Equatable {
        case idle
        case working
        case finished(String)
    }

    private var isPadDevice: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    private var currentPlatform: String {
        SourcesCatalogHelpers.platformSlug(isPad: self.isPadDevice)
    }

    private var canOpenJournal: Bool {
        self.appConfig.isPaired && self.appConfig.journalSendConfirmed
    }

    private var searchTerms: [String] {
        SourcesCatalogHelpers.searchTerms(for: self.searchQuery)
    }

    private var isSearching: Bool {
        !self.searchTerms.isEmpty
    }

    private var catalogState: SourcesCatalogLoadState {
        self.appConfig.sourcesCatalog.effectiveLoadState
    }

    private var catalog: SourcesCatalogPayload? {
        self.appConfig.sourcesCatalog.catalog
    }

    private var selfClientIDs: Set<String> {
        SourcesCatalogHelpers.selfClientIDSet(
            sharedSelfCID: self.appConfig.sharedSources.selfClientID,
            localFingerprintHex: self.appConfig.clientCertFingerprintHex
        )
    }

    var body: some View {
        let terms = self.searchTerms
        let searching = !terms.isEmpty
        let catalog = self.catalog
        let catalogDeviceSources = catalog?.deviceSources ?? []

        let filteredLocal = self.localRows.filter {
            SourcesCatalogHelpers.matchesLocalRow($0, terms: terms, catalogDeviceSources: catalogDeviceSources)
        }
        let partitionedLocal = SourcesViewRowBuilder.partitionedLocalRows(filteredLocal)

        let filteredSyncs = (catalog?.syncs ?? []).filter {
            SourcesCatalogHelpers.matchesSync($0, terms: terms)
        }

        let candidateImporters = searching
            ? (catalog?.importers ?? [])
            : (catalog?.importers ?? []).filter(\.popular)
        let filteredImporters = candidateImporters.filter {
            SourcesCatalogHelpers.matchesImporter($0, terms: terms)
        }

        let showChooseFiles = !searching || SourcesCatalogHelpers.matchesChooseFilesRow(terms: terms)

        let allOtherDeviceRows = catalog.map {
            SourcesCatalogHelpers.otherDeviceRows(
                catalog: $0,
                currentPlatform: self.currentPlatform,
                selfClientIDs: self.selfClientIDs
            )
        } ?? []
        let filteredOtherDevices = allOtherDeviceRows.filter {
            SourcesCatalogHelpers.matchesOtherDevice($0, terms: terms)
        }

        let hasAnySearchMatch = !filteredLocal.isEmpty
            || !filteredSyncs.isEmpty
            || !filteredImporters.isEmpty
            || !filteredOtherDevices.isEmpty
            || (searching && showChooseFiles)

        ScrollView {
            VStack(alignment: .leading, spacing: ShellMetrics.sectionGap) {
                self.searchBar

                if searching && !hasAnySearchMatch {
                    self.emptySearchCard
                } else {
                    // Section 1: Turn on on this iPhone / iPad (instant, local-first)
                    if !partitionedLocal.available.isEmpty {
                        self.localSection(
                            title: self.isPadDevice
                                ? AppStrings.ios_addmore_section_thisipad()
                                : AppStrings.ios_addmore_section_thisiphone(),
                            rows: partitionedLocal.available,
                            identifier: "addMore.section.local"
                        )
                    }

                    if !partitionedLocal.active.isEmpty {
                        self.localSection(
                            title: self.isPadDevice
                                ? AppStrings.ios_addmore_section_activeipad()
                                : AppStrings.ios_addmore_section_activeiphone(),
                            rows: partitionedLocal.active,
                            identifier: "addMore.section.localActive"
                        )
                    }

                    // Section 2: Connect to your journal (live catalog syncs)
                    if !filteredSyncs.isEmpty {
                        self.syncsSection(filteredSyncs)
                    }

                    // Section 3: Import from another app (native file picker + live catalog importers)
                    if showChooseFiles || !filteredImporters.isEmpty || (catalog != nil && !searching && self.canOpenJournal) {
                        self.importersSection(
                            showChooseFiles: showChooseFiles,
                            importers: filteredImporters,
                            showBrowseAll: catalog != nil && !searching && self.canOpenJournal
                        )
                    }

                    // Section 4: Available on your other devices (read-only, self_cid excluded)
                    if let catalog, (!filteredOtherDevices.isEmpty || (catalog.devicesUnavailable && !searching)) {
                        self.otherDevicesSection(
                            rows: filteredOtherDevices,
                            devicesUnavailable: catalog.devicesUnavailable
                        )
                    }

                    // Graceful fallback when catalog is unavailable / unpaired / older journal (404)
                    if catalog == nil && !searching {
                        self.catalogFallbackSection
                    }
                }

                if !searching {
                    // No source list is ever complete; the last card names the door for
                    // what isn't here yet — the same support site the help area links to.
                    AddMoreSuggestionsCard()
                }
            }
            .frame(maxWidth: self.horizontalSizeClass == .regular ? 560 : .infinity, alignment: .leading)
            .padding(ShellMetrics.screenMargin)
            .frame(maxWidth: .infinity)
        }
        .background(Color.deckGround.ignoresSafeArea())
        .navigationTitle(SourceVocabulary.addMoreTitle)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("shell.pane.addMore")
        .fileImporter(
            isPresented: self.$isPickingFiles,
            allowedContentTypes: InAppImport.acceptedContentTypes,
            allowsMultipleSelection: true
        ) { result in
            self.handleFileImportResult(result)
        }
        .onAppear {
            self.appConfig.sourcesCatalog.refresh(force: true)
            self.appConfig.sharedSources.refresh(detail: false)
        }
        .task {
            await refreshNowPeriodically { self.now = Date() }
        }
    }

    // MARK: - Search Bar

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(
                AppStrings.ios_addmore_search_placeholder(),
                text: self.$searchQuery
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .submitLabel(.search)
            .frame(minHeight: 44)
            .accessibilityLabel(AppStrings.ios_addmore_search_label())
            .accessibilityIdentifier("addMore.search")

            if !self.searchQuery.isEmpty {
                Button {
                    self.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppStrings.ios_addmore_search_clear())
                .accessibilityIdentifier("addMore.search.clear")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, self.searchQuery.isEmpty ? 14 : 4)
        .background(Color.deckSurfaceRaised, in: ShellMetrics.cardShape)
        .overlay {
            ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.75)
        }
    }

    private var emptySearchCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(AppStrings.ios_addmore_search_empty(self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("addMore.search.empty")

            Button {
                self.searchQuery = ""
            } label: {
                Text(AppStrings.ios_addmore_search_clear())
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(BrandQuietButtonStyle())
            .accessibilityIdentifier("addMore.search.emptyClear")
        }
        .padding(ShellMetrics.surfacePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.deckSurface, in: ShellMetrics.cardShape)
        .overlay {
            ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
        }
    }

    // MARK: - Section 1: Local Sources

    private func localSection(title: String, rows: [SourcesViewRow], identifier: String) -> some View {
        VStack(alignment: .leading, spacing: ShellMetrics.sectionSpacing) {
            self.sectionHeader(title, identifier: identifier)
            VStack(alignment: .leading, spacing: ShellMetrics.gutter) {
                ForEach(rows) { row in
                    let choosing = row.source.kind == .obsidian && self.obsidianTransfer?.choosingVault == true
                    let count = row.source.offersRemoteSourceCard && !choosing
                        ? self.appConfig.sharedSources.others(row.source.id).count
                        : 0
                    SourceRowView(
                        source: row.source,
                        otherDeviceCount: count,
                        isJournalPairedOverride: self.appConfig.isPaired
                    ) {
                        self.onSelect(row.route)
                    }
                }
            }
        }
    }

    // MARK: - Section 2: Journal Syncs

    private func syncsSection(_ syncs: [SourcesCatalogPayload.SyncItem]) -> some View {
        VStack(alignment: .leading, spacing: ShellMetrics.sectionSpacing) {
            self.sectionHeader(
                AppStrings.ios_addmore_section_syncs(),
                identifier: "addMore.section.syncs"
            )
            VStack(alignment: .leading, spacing: ShellMetrics.gutter) {
                ForEach(syncs) { sync in
                    self.syncRow(sync)
                }
            }
        }
    }

    private func syncRow(_ sync: SourcesCatalogPayload.SyncItem) -> some View {
        Button {
            if let path = sync.validatedPath {
                self.pendingJournalOpen?.open(path: path)
            }
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: SourcesCatalogHelpers.sfSymbol(for: sync.icon))
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(self.syncGlyphColor(for: sync.status))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 28, height: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text(sync.name)
                        .font(ShellFont.tileName)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !sync.statusLabel.isEmpty {
                        HStack(spacing: 6) {
                            self.syncStatusMarker(for: sync.status)
                            Text(sync.statusLabel)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(self.syncStatusTextColor(for: sync.status))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if !sync.description.isEmpty {
                        Text(sync.description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 12)

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(height: 24)
                    .accessibilityHidden(true)
            }
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(ShellMetrics.cardShape)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(
                    sync.status == "attention" ? Color.red.opacity(0.45) : Color.deckHairline,
                    lineWidth: sync.status == "attention" ? 1 : 0.5
                )
            }
        }
        .buttonStyle(.plain)
        .disabled(sync.validatedPath == nil || !self.canOpenJournal)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(sync.name)
        .accessibilityValue([sync.statusLabel, sync.description].filter { !$0.isEmpty }.joined(separator: ". "))
        .accessibilityHint(AppStrings.ios_addmore_sync_hint(sync.name))
        .accessibilityIdentifier("addMore.sync.\(sync.slug)")
    }

    @ViewBuilder
    private func syncStatusMarker(for status: String) -> some View {
        switch status {
        case "connected":
            Circle()
                .fill(Color.solSavedGreen)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
        case "attention":
            ZStack {
                Circle().strokeBorder(Color.red, lineWidth: 1.5)
                Capsule().fill(Color.red).frame(width: 6, height: 1.5)
            }
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
        case "setting_up":
            Circle()
                .fill(Color.solOrangeAdaptive)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
        case "paused":
            HStack(spacing: 1.5) {
                Capsule().fill(.secondary).frame(width: 2.5, height: 8)
                Capsule().fill(.secondary).frame(width: 2.5, height: 8)
            }
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
        default:
            Circle()
                .strokeBorder(.secondary, lineWidth: 1.5)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
        }
    }

    private func syncGlyphColor(for status: String) -> Color {
        switch status {
        case "connected", "setting_up": .solOrangeAdaptive
        case "attention": .red
        default: .secondary
        }
    }

    private func syncStatusTextColor(for status: String) -> Color {
        switch status {
        case "attention": .red
        case "connected": .primary
        case "setting_up": .solOrangeAdaptive
        default: .secondary
        }
    }

    // MARK: - Section 3: Importers

    private func importersSection(
        showChooseFiles: Bool,
        importers: [SourcesCatalogPayload.ImporterItem],
        showBrowseAll: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: ShellMetrics.sectionSpacing) {
            self.sectionHeader(
                AppStrings.ios_addmore_section_importers(),
                identifier: "addMore.section.importers"
            )
            VStack(alignment: .leading, spacing: ShellMetrics.gutter) {
                if showChooseFiles {
                    self.chooseFilesRow
                    self.intakeOutcomeView
                }

                ForEach(importers) { importer in
                    self.importerRow(importer)
                }

                if showBrowseAll {
                    self.browseAllImportersRow
                }
            }
        }
    }

    private var chooseFilesRow: some View {
        Button {
            self.isPickingFiles = true
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.solOrangeAdaptive)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 28, height: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text(AppStrings.ios_addmore_import_choosefiles())
                        .font(ShellFont.tileName)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(AppStrings.ios_addmore_import_choosefiles_detail())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(height: 24)
                    .accessibilityHidden(true)
            }
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(ShellMetrics.cardShape)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(Color.solOrange.opacity(0.45), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .disabled(self.intake == .working || self.shareImportStore == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(AppStrings.ios_addmore_import_choosefiles())
        .accessibilityValue(AppStrings.ios_addmore_import_choosefiles_detail())
        .accessibilityHint(AppStrings.ios_addmore_import_choosefiles_hint())
        .accessibilityIdentifier("addMore.import.chooseFiles")
    }

    @ViewBuilder
    private var intakeOutcomeView: some View {
        switch self.intake {
        case .idle:
            EmptyView()
        case .working:
            HStack(spacing: 8) {
                ProgressView()
                Text(AppStrings.ios_app_localsaving())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            .accessibilityIdentifier("addMore.import.working")
        case .finished(let text):
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("addMore.import.outcome")
        }
    }

    private func importerRow(_ importer: SourcesCatalogPayload.ImporterItem) -> some View {
        Button {
            if let path = importer.validatedPath {
                self.pendingJournalOpen?.open(path: path)
            }
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: SourcesCatalogHelpers.sfSymbol(for: importer.icon))
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.solOrangeAdaptive)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 28, height: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text(importer.name)
                        .font(ShellFont.tileName)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !importer.scopeLabel.isEmpty {
                        Text(importer.scopeLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color.deckSurfaceRaised, in: Capsule())
                            .overlay {
                                Capsule().stroke(Color.deckHairline, lineWidth: 0.5)
                            }
                    }

                    if !importer.description.isEmpty {
                        Text(importer.description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 12)

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(height: 24)
                    .accessibilityHidden(true)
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
        .disabled(importer.validatedPath == nil || !self.canOpenJournal)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(importer.name)
        .accessibilityValue([importer.scopeLabel, importer.description].filter { !$0.isEmpty }.joined(separator: ". "))
        .accessibilityHint(AppStrings.ios_addmore_importer_hint(importer.name))
        .accessibilityIdentifier("addMore.importer.\(importer.slug)")
    }

    private var browseAllImportersRow: some View {
        Button {
            self.pendingJournalOpen?.open(path: "/app/sources/#add")
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "safari")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 28, height: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text(AppStrings.ios_addmore_import_browseall())
                        .font(ShellFont.tileName)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(AppStrings.ios_addmore_import_browseall_detail())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(height: 24)
                    .accessibilityHidden(true)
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
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(AppStrings.ios_addmore_import_browseall())
        .accessibilityValue(AppStrings.ios_addmore_import_browseall_detail())
        .accessibilityIdentifier("addMore.import.browseAll")
    }

    // MARK: - Section 4: Other Devices (Read-Only)

    private func otherDevicesSection(
        rows: [OtherDeviceSourceRow],
        devicesUnavailable: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: ShellMetrics.sectionSpacing) {
            self.sectionHeader(
                AppStrings.ios_addmore_section_otherdevices(),
                identifier: "addMore.section.otherDevices"
            )
            VStack(alignment: .leading, spacing: ShellMetrics.gutter) {
                ForEach(rows) { row in
                    self.otherDeviceCard(row)
                }
                if devicesUnavailable {
                    Text(AppStrings.ios_addmore_otherdevices_unavailable())
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("addMore.otherDevices.unavailable")
                }
            }
        }
    }

    private func otherDeviceCard(_ row: OtherDeviceSourceRow) -> some View {
        let usedOnText: String? = row.otherDeviceLabels.isEmpty
            ? nil
            : AppStrings.ios_addmore_otherdevices_usedon(AppStrings.joinedComma(row.otherDeviceLabels))

        return HStack(alignment: .top, spacing: 14) {
            Image(systemName: SourcesCatalogHelpers.sfSymbol(for: row.source.icon))
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
                .frame(width: 28, height: 24, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(row.source.name)
                    .font(ShellFont.tileName)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if !row.source.scopeLabel.isEmpty {
                    Text(row.source.scopeLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.deckSurfaceRaised, in: Capsule())
                        .overlay {
                            Capsule().stroke(Color.deckHairline, lineWidth: 0.5)
                        }
                }

                if !row.source.description.isEmpty {
                    Text(row.source.description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let usedOnText {
                    Text(usedOnText)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.solOrangeAdaptive)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(ShellMetrics.surfacePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.deckSurface, in: ShellMetrics.cardShape)
        .overlay {
            ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("addMore.otherDevice.\(row.source.slug)")
    }

    // MARK: - Graceful Fallback

    @ViewBuilder
    private var catalogFallbackSection: some View {
        if !self.appConfig.isPaired {
            VStack(alignment: .leading, spacing: 10) {
                Text(AppStrings.ios_addmore_fallback_unpaired_title())
                    .font(ShellFont.tileName)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(AppStrings.ios_addmore_fallback_unpaired_body())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let openSetup = self.openJournalSetupAction {
                    CreateJournalButton(identifier: "addMore.createJournal")
                        .buttonStyle(JournalSetupPrimaryButtonStyle())
                    Button {
                        if let push = self.pushShellDestination {
                            push(.pairFlow)
                        } else {
                            openSetup()
                        }
                    } label: {
                        Text(AppStrings.ios_addmore_fallback_unpaired_action())
                    }
                    .buttonStyle(JournalSetupSecondaryButtonStyle())
                    .accessibilityIdentifier("addMore.fallback.connectJournal")
                }
            }
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("addMore.fallback.unpaired")
        } else if self.appConfig.awaitingMarkConfirmation {
            Text(AppStrings.ios_addmore_fallback_mark_body())
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(ShellMetrics.surfacePadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.deckSurface, in: ShellMetrics.cardShape)
                .overlay {
                    ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
                }
                .accessibilityIdentifier("addMore.fallback.mark")
        } else if case .loading = self.catalogState {
            HStack(spacing: 10) {
                ProgressView()
                Text(AppStrings.ios_addmore_catalog_loading())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
            }
            .accessibilityIdentifier("addMore.catalog.loading")
        } else {
            let isUnsupported = self.catalogState == .unsupported
            VStack(alignment: .leading, spacing: 12) {
                Text(
                    isUnsupported
                        ? AppStrings.ios_addmore_fallback_unsupported_body()
                        : AppStrings.ios_addmore_fallback_offline_body()
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        self.pendingJournalOpen?.open(path: "/app/sources/")
                    } label: {
                        Text(AppStrings.ios_addmore_fallback_opensources())
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(BrandQuietButtonStyle())
                    .accessibilityIdentifier("addMore.fallback.openSources")

                    Button {
                        self.pendingJournalOpen?.open(path: "/app/import/")
                    } label: {
                        Text(AppStrings.ios_addmore_fallback_openimports())
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(BrandQuietButtonStyle())
                    .accessibilityIdentifier("addMore.fallback.openImports")
                }
            }
            .padding(ShellMetrics.surfacePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.deckSurface, in: ShellMetrics.cardShape)
            .overlay {
                ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(isUnsupported ? "addMore.fallback.unsupported" : "addMore.fallback.offline")
        }
    }

    // MARK: - Helpers

    private func sectionHeader(_ title: String, identifier: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(nil)
            .padding(.leading, 4)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(identifier)
    }

    private func handleFileImportResult(_ result: Result<[URL], any Error>) {
        guard self.intake != .working else { return }
        switch result {
        case .success(let urls):
            guard !urls.isEmpty, let queue = self.shareImportStore else { return }
            self.intake = .working
            let drainGate = self.foregroundDrainGate
            let transferHolder = self.shareTransferHolder
            Task {
                let results = await InAppImport.accept(fileURLs: urls, queue: queue)
                if let text = InAppImport.outcomeText(for: results) {
                    self.finishIntake(text)
                } else {
                    self.intake = .idle
                }
                await drainGate?.requestDrain()
                await transferHolder?.refreshActiveItems()
            }
        case .failure:
            self.finishIntake(ShareImportFailure.unreadable.message)
        }
    }

    private func finishIntake(_ text: String) {
        self.intake = .finished(text)
        AccessibilityNotification.Announcement(text).post()
    }

    private var localRows: [SourcesViewRow] {
        let watchLane = self.watchPipelineInputs.assembly(now: self.now).lane
        let waitingCount = self.watchUploaderHolder?.pendingCount ?? 0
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
            safari: self.safariSource.map { safariSourceModel(snapshot: $0.snapshot, extensionOn: $0.extensionOn, isJournalPaired: self.appConfig.isPaired, hasLoaded: $0.hasLoaded, everSetUp: $0.everSetUp) },
            obsidian: self.obsidianSourceHandle.map { makeObsidianSource($0.source, isJournalPaired: self.appConfig.isPaired) },
            screenshots: self.screenshotsSourceHandle.map { makeScreenshotsSource($0.source) },
            photos: self.photosRowSource,
            folders: self.foldersSourceHandle.map { makeFoldersSource($0.source) }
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
