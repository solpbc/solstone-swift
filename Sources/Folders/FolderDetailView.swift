// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstonePhotosCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Pure view-presentation model for the folder photo-selection block on iOS and iPadOS.
/// Uses the shared `FolderPhotoControlsPolicy` and `FolderPhotoWire` route builder.
nonisolated struct FolderPhotoDetailPresentation: Equatable, Sendable {
    enum PrimaryStatus: Equatable, Sendable {
        case scanning
        case scanPaused
        case choose
        case paused
        case counts(inJournal: Int, selected: Int)
        case inJournalOnly(Int)
        case olderScanned
        case waitingNew
        case noneYet
    }

    enum ExportNotice: Equatable, Sendable {
        case googleTakeout
        case generic
    }

    enum JournalAction: Equatable, Sendable {
        case none
        case chooseInitial(path: String)
        case chooseOlder(prominent: Bool, path: String)
        case openInJournal(path: String)

        var path: String? {
            switch self {
            case .none: nil
            case .chooseInitial(let path), .chooseOlder(_, let path), .openInJournal(let path): path
            }
        }

        var isProminent: Bool {
            switch self {
            case .chooseInitial: true
            case .chooseOlder(let prominent, _): prominent
            case .openInJournal, .none: false
            }
        }
    }

    let isVisible: Bool
    let showsOptInSwitch: Bool
    let showsSetupIntro: Bool
    let showsControls: Bool
    let showsScanOlderAction: Bool
    let showsStatus: Bool
    let primaryStatus: PrimaryStatus?
    let waitingOnDevice: Int
    let unavailable: Int
    let selectedOriginals: Int
    let undated: Int
    let exportNotice: ExportNotice?
    let journalAction: JournalAction

    init(
        folder: FolderRecord,
        folderPhotosCapabilityListed: Bool?,
        isPaired: Bool,
        hasHeldOutPhotoHistory: Bool,
        olderPhotoHistoryScanned: Bool,
        recognizedExport: PhotoRecognizedExportHint?,
        photoStatus: FolderPhotoStatusSummary?
    ) {
        let isSetup = folder.mode == .settingUp
        let policy = FolderPhotoControlsPolicy(
            folderID: folder.id,
            folderPhotosCapabilityListed: folderPhotosCapabilityListed,
            isSetup: isSetup,
            kindsPhotosEnabled: folder.kinds.photos,
            photoPathOptedIn: folder.photoPathOptedIn,
            photoHistoryOptedIn: folder.photoHistoryOptedIn,
            hasHeldOutPhotoHistory: hasHeldOutPhotoHistory,
            olderPhotoHistoryScanned: olderPhotoHistoryScanned,
            photoStatus: photoStatus
        )

        let wideningUnopted = isSetup && folder.returning && !folder.photoPathOptedIn
        let visible = policy.showsSharedPhotoControls && folder.mode != .off && !wideningUnopted
        let showOptIn = visible && !isSetup
        let showSetupIntro = visible && isSetup && !folder.returning
        let showControls = visible && policy.showsInterpretationAndOriginals
        let showScanOlder = visible
            && policy.showsScanOlderPhotosAction
            && folder.mode == .on
            && folder.attention == nil

        let showStatus = visible && !isSetup && folder.photoPathOptedIn && photoStatus != nil

        let primary: PrimaryStatus?
        if showStatus, let status = photoStatus {
            let counts = status.counts
            if status.state == "setting_up" && status.substate == "scanning" {
                primary = .scanning
            } else if status.state == "setting_up" && status.substate == "scan_paused" {
                primary = .scanPaused
            } else if policy.showsChooseInitialRangeInJournal {
                primary = .choose
            } else if status.state == "paused" {
                primary = .paused
            } else if counts.selected > 0 {
                primary = .counts(inJournal: counts.inJournal, selected: counts.selected)
            } else if counts.inJournal > 0 {
                primary = .inJournalOnly(counts.inJournal)
            } else if policy.showsOlderPhotosScannedPrompt {
                primary = .olderScanned
            } else if hasHeldOutPhotoHistory || !folder.photoHistoryOptedIn {
                primary = .waitingNew
            } else {
                primary = .noneYet
            }
        } else {
            primary = nil
        }

        let exportHint = recognizedExport ?? photoStatus?.recognizedExport
        let notice: ExportNotice?
        if visible && showControls, let exportHint {
            notice = exportHint.kind == "google_takeout" ? .googleTakeout : .generic
        } else {
            notice = nil
        }

        let action: JournalAction
        if visible && isPaired && !isSetup && folder.photoPathOptedIn {
            if policy.showsChooseInitialRangeInJournal {
                action = .chooseInitial(path: policy.journalHistoryReviewPath)
            } else if policy.showsOlderPhotosScannedPrompt {
                action = .chooseOlder(prominent: !policy.showsActiveCounts, path: policy.journalHistoryReviewPath)
            } else if policy.showsOpenInJournalAction {
                action = .openInJournal(path: policy.journalDetailPath)
            } else {
                action = .none
            }
        } else {
            action = .none
        }

        self.isVisible = visible
        self.showsOptInSwitch = showOptIn
        self.showsSetupIntro = showSetupIntro
        self.showsControls = showControls
        self.showsScanOlderAction = showScanOlder
        self.showsStatus = showStatus
        self.primaryStatus = primary
        self.waitingOnDevice = showStatus ? max(0, photoStatus?.counts.waitingOnDevice ?? 0) : 0
        self.unavailable = showStatus ? max(0, photoStatus?.counts.unavailable ?? 0) : 0
        self.selectedOriginals = showStatus ? max(0, photoStatus?.counts.selectedOriginals ?? 0) : 0
        self.undated = showStatus ? max(0, photoStatus?.counts.undated ?? 0) : 0
        self.exportNotice = notice
        self.journalAction = action
    }
}

/// Single configured folder setup and steady-state detail view (`‹ folders`).
struct FolderDetailView: View {
    let folderID: String

    @Environment(AppConfig.self) private var appConfig
    @Environment(FoldersSourceHandle.self) private var handle
    @Environment(PendingJournalOpenState.self) private var pendingJournalOpen: PendingJournalOpenState?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss

    @State private var selectedRange: FolderBackfillRange = .last30Days
    @State private var showingOlderChooser = false
    @State private var showingRechoosePicker = false
    @State private var rechooseRefusal: FoldersPickerNotice?
    @State private var showingRemoveDialog = false
    @State private var isConfirming = false
    @State private var showingCloudConfirm = false
    @State private var showingSoftwareConfirm = false
    @State private var expandedSoftwarePackages = false
    @State private var now = Date()

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    var body: some View {
        let engine = self.handle.source
        Group {
            if let folder = engine.folder(id: self.folderID) {
                self.content(folder: folder, engine: engine)
            } else {
                EmptyView()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: self.folderID) { _, _ in
            self.rechooseRefusal = nil
            self.showingOlderChooser = false
            self.expandedSoftwarePackages = false
        }
        .onChange(of: self.appConfig.journalSendConfirmed) { _, confirmed in
            if !confirmed { self.showingOlderChooser = false }
        }
        .refreshPeriodicallyWhileActive { self.now = Date() }
    }

    private func content(folder: FolderRecord, engine: FoldersEngine) -> some View {
        let state = FoldersEngine.stateForFolder(folder)
        let canSetUp = self.appConfig.journalSendConfirmed
        let isSetup = folder.mode == .settingUp
        let previewRange = canSetUp && (isSetup || self.showingOlderChooser) ? self.selectedRange : nil
        let photoPresentation = FolderPhotoDetailPresentation(
            folder: folder,
            folderPhotosCapabilityListed: engine.folderPhotosCapabilityListed,
            isPaired: canSetUp,
            hasHeldOutPhotoHistory: engine.hasHeldOutPhotoHistory(for: folder.id),
            olderPhotoHistoryScanned: engine.olderPhotoHistoryScanned(for: folder.id),
            recognizedExport: engine.recognizedExport(for: folder.id),
            photoStatus: engine.photoStatus(for: folder.id)
        )

        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                self.stateBlock(folder: folder, state: state, engine: engine)

                if !canSetUp {
                    JournalPrerequisite(history: true)
                }
                if canSetUp || !isSetup {
                    self.kindsBlock(folder: folder, engine: engine, isSetup: isSetup)
                    if (folder.mode == .on || folder.mode == .paused)
                        && self.showsSoftwareSection(folder: folder, engine: engine)
                    {
                        self.softwarePackagesBlock(folder: folder, engine: engine)
                    }
                    if photoPresentation.isVisible {
                        self.photoSelectionBlock(folder: folder, engine: engine, presentation: photoPresentation)
                    }
                    self.facetBlock(folder: folder, engine: engine, isSetup: isSetup)
                    if previewRange != nil {
                        self.rangeAndPreviewBlock(folder: folder, engine: engine)
                    }
                    if self.showsCloudBlock(folder: folder, engine: engine) {
                        self.cloudBlock(folder: folder, engine: engine)
                    }
                }

                self.factsBlock(folder: folder)

                self.removeFooter(folder: folder)
            }
            .paneColumn()
            .padding()
            .frame(maxWidth: .infinity)
        }
        .background(Color.deckGround.ignoresSafeArea())
        .task(id: [folder.id, previewRange?.rawValue]) {
            if let previewRange {
                await engine.computePreview(folderID: folder.id, range: previewRange)
            } else if canSetUp {
                await engine.refreshJournalMetadata()
            }
        }
        .navigationTitle(folder.name)
        .accessibilityIdentifier("folders.detail.\(folder.id)")
        .fileImporter(
            isPresented: self.$showingRechoosePicker,
            allowedContentTypes: [UTType.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task {
                    let outcome = await engine.rechooseFolderResult(folderID: folder.id, url: url)
                    guard self.folderID == folder.id else { return }
                    switch outcome {
                    case .succeeded:
                        self.rechooseRefusal = nil
                    case .refused(let notice):
                        self.rechooseRefusal = notice
                    }
                }
            }
        }
        .confirmationDialog(
            FoldersVocabulary.cloudConfirmTitle,
            isPresented: self.$showingCloudConfirm,
            titleVisibility: .visible
        ) {
            Button(FoldersVocabulary.cloudToggle) {
                Task {
                    await engine.setDownloadsFromCloud(folderID: folder.id, on: true)
                    if folder.mode == .settingUp || self.showingOlderChooser {
                        await engine.computePreview(folderID: folder.id, range: self.selectedRange)
                    }
                }
            }
            .accessibilityIdentifier("folders.detail.cloud.confirm")
            Button(FoldersVocabulary.cancel, role: .cancel) {}
        } message: {
            Text(self.cloudConfirmMessage(folder: folder, engine: engine))
        }
        .confirmationDialog(
            FoldersVocabulary.softwareConfirmTitle,
            isPresented: self.$showingSoftwareConfirm,
            titleVisibility: .visible
        ) {
            Button(FoldersVocabulary.softwareConfirmAction) {
                Task {
                    await engine.setIncludeSoftwarePackages(folderID: folder.id, on: true)
                    if self.showingOlderChooser {
                        await engine.computePreview(folderID: folder.id, range: self.selectedRange)
                    }
                }
            }
            .accessibilityIdentifier("folders.detail.software.confirm")
            Button(FoldersVocabulary.cancel, role: .cancel) {}
        } message: {
            Text(FoldersVocabulary.softwareConfirmBody)
        }
        .confirmationDialog(
            FoldersVocabulary.removeHeading(folder: folder.name),
            isPresented: self.$showingRemoveDialog,
            titleVisibility: .visible
        ) {
            Button(FoldersVocabulary.remove, role: .destructive) {
                engine.removeFolder(folderID: folder.id)
                self.dismiss()
            }
            Button(FoldersVocabulary.cancel, role: .cancel) {}
        } message: {
            Text(FoldersVocabulary.removeBody(folder: folder.name))
        }
    }

    // MARK: - State Block

    private func stateBlock(folder: FolderRecord, state: SourceState, engine: FoldersEngine) -> some View {
        SourceDetailBlock(title: LocationVocabulary.stateBlockTitle) {
            VStack(alignment: .leading, spacing: 12) {
                SourceDetailVerdictLine(state: state)
                    .accessibilityIdentifier("folders.detail.verdict")

                if engine.isChoiceUnsaved {
                    SourceDetailReasonLine(message: FoldersVocabulary.choiceNotSaved)
                        .accessibilityIdentifier("folders.detail.notSaved")
                }

                if folder.mode != .settingUp {
                    Toggle(folder.name, isOn: Binding(
                        get: { folder.mode != .off },
                        set: { enabled in
                            if enabled {
                                engine.turnOn(folderID: folder.id)
                                self.showingOlderChooser = false
                            } else {
                                self.showingOlderChooser = false
                                engine.turnOff(folderID: folder.id)
                            }
                        }
                    ))
                    .tint(.solOrange)
                    .frame(minHeight: 44)
                    .disabled(folder.mode == .off && !self.appConfig.journalSendConfirmed)
                    .accessibilityIdentifier("folders.detail.toggle")
                }

                if folder.mode != .off && folder.attention != nil {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(FoldersVocabulary.attentionReason(folder: folder.name))
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("folders.detail.attention")

                        Button(FoldersVocabulary.attentionAction) {
                            self.rechooseRefusal = nil
                            self.showingRechoosePicker = true
                        }
                        .buttonStyle(BrandProminentButtonStyle())
                        .controlSize(.large)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .accessibilityIdentifier("folders.detail.rechoose")

                        if let refusal = self.rechooseRefusal {
                            let message: String? = switch refusal {
                            case .refusedProvider:
                                FoldersVocabulary.refusedProvider
                            case .refusedLocal:
                                FoldersVocabulary.refusedLocal
                            case .notSaved:
                                FoldersVocabulary.notSaved
                            case .alreadyAdded, .overlap:
                                nil
                            }
                            if let message {
                                SourceDetailReasonLine(message: message)
                                    .accessibilityIdentifier("folders.detail.pickerNotice")
                            }
                        }
                    }
                } else {
                    switch folder.mode {
                    case .settingUp:
                        Text(FoldersVocabulary.honestyLine(isPad: self.isPad))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("folders.detail.honesty")

                    case .on:
                        if !engine.isPaired {
                            SourceDetailReasonLine(message: FoldersVocabulary.unpaired)
                                .accessibilityIdentifier("folders.detail.unpaired")
                        } else if engine.capabilityListed == false {
                            SourceDetailReasonLine(message: FoldersVocabulary.journalUpdate)
                                .accessibilityIdentifier("folders.detail.capabilityHold")
                        }

                        let waiting = engine.displayWaitingCount(for: folder)
                        if folder.backfillTotal > 0 && folder.backfillDone < folder.backfillTotal {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(FoldersVocabulary.pageProgress(done: folder.backfillDone, total: folder.backfillTotal))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(FoldersVocabulary.backfillStatus)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityIdentifier("folders.detail.progress")
                        } else if waiting > 0 {
                            Text(FoldersVocabulary.waiting(waiting))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("folders.detail.waiting")
                        }

                        // Honesty line shown while setting up or on; omitted while paused or off.
                        Text(FoldersVocabulary.honestyLine(isPad: self.isPad))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("folders.detail.honesty")

                        HStack(spacing: 10) {
                            Button(FoldersVocabulary.pause) {
                                engine.pause(folderID: folder.id)
                            }
                            .buttonStyle(BrandQuietButtonStyle())
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("folders.detail.pause")

                            Button(FoldersVocabulary.checkNow) {
                                Task {
                                    await engine.checkNow(folderID: folder.id)
                                }
                            }
                            .buttonStyle(BrandQuietButtonStyle())
                            .disabled(engine.isChecking)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("folders.detail.checkNow")
                        }

                        if self.appConfig.journalSendConfirmed && !self.showingOlderChooser {
                            Button(FoldersVocabulary.bringInOlder) {
                                self.showingOlderChooser = true
                            }
                            .buttonStyle(.plain)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.solOrangeAdaptive)
                            .frame(minHeight: 44, alignment: .leading)
                            .accessibilityIdentifier("folders.detail.bringInOlder")
                        }

                    case .paused:
                        SourceDetailReasonLine(message: FoldersVocabulary.pausedFolder)
                            .accessibilityIdentifier("folders.detail.pausedReason")

                        Button(FoldersVocabulary.resume) {
                            Task {
                                await engine.resume(folderID: folder.id)
                            }
                        }
                        .buttonStyle(BrandProminentButtonStyle())
                        .controlSize(.large)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .accessibilityIdentifier("folders.detail.resume")

                    case .off:
                        SourceDetailReasonLine(message: FoldersVocabulary.offReason)
                            .accessibilityIdentifier("folders.detail.offReason")
                    }
                }

                // Non-fatal file-level honesty notices (E3 / E4).
                if folder.mode == .on && folder.cantRead > 0 {
                    HStack(spacing: 10) {
                        Text(FoldersVocabulary.cantRead(folder.cantRead))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button(FoldersVocabulary.tryAgain) {
                            Task { await engine.checkNow(folderID: folder.id) }
                        }
                        .font(.footnote.weight(.medium))
                        .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("folders.detail.cantRead")
                }

                if folder.fallbackToDetails > 0 {
                    Text(FoldersVocabulary.fallbackToDetails(folder.fallbackToDetails))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("folders.detail.fallback")
                }
            }
        }
    }

    // MARK: - Kinds Block

    private func kindsBlock(folder: FolderRecord, engine: FoldersEngine, isSetup: Bool) -> some View {
        SourceDetailBlock(title: FoldersVocabulary.whatComesIn) {
            VStack(alignment: .leading, spacing: 12) {
                self.kindToggle(
                    title: FoldersVocabulary.kindNotes,
                    description: FoldersVocabulary.kindNotesDesc,
                    id: "notes",
                    isOn: self.kindBinding(folder: folder, engine: engine, keyPath: \.notes)
                )
                self.kindToggle(
                    title: FoldersVocabulary.kindDocuments,
                    description: FoldersVocabulary.kindDocumentsDesc,
                    id: "documents",
                    isOn: self.kindBinding(folder: folder, engine: engine, keyPath: \.documents)
                )
                self.kindToggle(
                    title: FoldersVocabulary.kindTranscripts,
                    description: FoldersVocabulary.kindTranscriptsDesc,
                    id: "transcripts",
                    isOn: self.kindBinding(folder: folder, engine: engine, keyPath: \.transcripts)
                )
                self.kindToggle(
                    title: FoldersVocabulary.kindScreenshots,
                    description: FoldersVocabulary.kindScreenshotsDesc,
                    id: "screenshots",
                    isOn: self.kindBinding(folder: folder, engine: engine, keyPath: \.screenshots)
                )
                self.kindToggle(
                    title: FoldersVocabulary.kindPhotos,
                    description: FoldersVocabulary.kindPhotosDesc,
                    id: "photos",
                    isOn: self.kindBinding(folder: folder, engine: engine, keyPath: \.photos)
                )
                self.kindToggle(
                    title: FoldersVocabulary.kindOther,
                    description: FoldersVocabulary.kindOtherDesc,
                    id: "other",
                    isOn: self.kindBinding(folder: folder, engine: engine, keyPath: \.other)
                )

                if !folder.kinds.anySelected {
                    Text(FoldersVocabulary.chooseAtLeastOne)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("folders.detail.kindsValidation")
                } else if !isSetup {
                    Text(FoldersVocabulary.kindsGoingForward)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func kindToggle(title: String, description: String, id: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(ShellFont.tileName)
                    .foregroundStyle(.primary)
                Text(description)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(.solOrange)
        .frame(minHeight: 44)
        .accessibilityIdentifier("folders.detail.kind.\(id)")
    }

    private func kindBinding(
        folder: FolderRecord,
        engine: FoldersEngine,
        keyPath: WritableKeyPath<FolderKinds, Bool>
    ) -> Binding<Bool> {
        Binding(
            get: { folder.kinds[keyPath: keyPath] },
            set: { newValue in
                var updated = folder.kinds
                updated[keyPath: keyPath] = newValue
                engine.setKinds(folderID: folder.id, kinds: updated)
                if folder.mode == .settingUp || self.showingOlderChooser {
                    Task {
                        await engine.computePreview(folderID: folder.id, range: self.selectedRange)
                    }
                }
            }
        )
    }

    // MARK: - Folder Photo Selection Block

    private func photoSelectionBlock(
        folder: FolderRecord,
        engine: FoldersEngine,
        presentation: FolderPhotoDetailPresentation
    ) -> some View {
        SourceDetailBlock(
            title: FoldersVocabulary.photosHeading,
            titleIdentifier: "folders.detail.photos.section"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if presentation.showsOptInSwitch {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(FoldersVocabulary.photosUseSelection, isOn: Binding(
                            get: { folder.photoPathOptedIn },
                            set: { next in
                                engine.setPhotoPath(id: folder.id, enabled: next, includeHistory: false)
                            }
                        ))
                        .tint(.solOrange)
                        .frame(minHeight: 44)
                        .disabled(!folder.photoPathOptedIn && !self.appConfig.journalSendConfirmed)
                        .accessibilityIdentifier("folders.detail.photos.optIn")

                        Text(self.photoOptInCaption(folder: folder, engine: engine))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if presentation.showsSetupIntro {
                    Text(FoldersVocabulary.photosSetupIntro)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if presentation.showsControls {
                    Text(FoldersVocabulary.photosUseSelectionOn)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if presentation.showsControls {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(FoldersVocabulary.photosInterpretation)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)

                        self.photoInterpretationRow(
                            title: FoldersVocabulary.photosMixed,
                            option: .mixed,
                            selected: folder.photoInterpretation,
                            identifier: "folders.detail.photos.interpretation.mixed"
                        ) {
                            engine.setPhotoInterpretation(id: folder.id, interpretation: .mixed)
                        }

                        self.photoInterpretationRow(
                            title: FoldersVocabulary.photosPersonal,
                            option: .personalPhotoCollection,
                            selected: folder.photoInterpretation,
                            identifier: "folders.detail.photos.interpretation.personal"
                        ) {
                            engine.setPhotoInterpretation(id: folder.id, interpretation: .personalPhotoCollection)
                        }

                        Text(FoldersVocabulary.photosInterpretationNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(FoldersVocabulary.photosKeepOriginals, isOn: Binding(
                            get: { folder.keepOriginals },
                            set: { next in
                                engine.setKeepOriginals(id: folder.id, enabled: next)
                            }
                        ))
                        .tint(.solOrange)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("folders.detail.photos.keepOriginals")

                        Text(FoldersVocabulary.photosKeepOriginalsNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if presentation.showsStatus, let primary = presentation.primaryStatus {
                    self.photoStatusCard(primary: primary, presentation: presentation)
                }

                if let notice = presentation.exportNotice {
                    Text(notice == .googleTakeout
                         ? FoldersVocabulary.photosExportTakeout
                         : FoldersVocabulary.photosExportGeneric)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("folders.detail.photos.exportNotice")
                }

                if self.appConfig.journalSendConfirmed && presentation.showsScanOlderAction {
                    Button {
                        engine.scanOlderPhotoHistory(id: folder.id)
                    } label: {
                        self.photoActionButtonLabel(FoldersVocabulary.photosScanOlder)
                    }
                    .buttonStyle(BrandQuietButtonStyle())
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("folders.detail.photos.scanOlder")
                }

                self.photoJournalActionButton(presentation.journalAction)
            }
        }
    }

    private func photoInterpretationRow(
        title: String,
        option: FolderPhotoInterpretation,
        selected: FolderPhotoInterpretation,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        let isSelected = selected == option
        return Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.solOrangeAdaptive : .secondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier(identifier)
    }

    private func photoOptInCaption(folder: FolderRecord, engine: FoldersEngine) -> String {
        if !folder.photoPathOptedIn {
            return FoldersVocabulary.photosUseSelectionOff
        }
        if engine.hasHeldOutPhotoHistory(for: folder.id) {
            return FoldersVocabulary.photosFutureOnlyNote
        }
        return FoldersVocabulary.photosUseSelectionOn
    }

    private func photoStatusCard(
        primary: FolderPhotoDetailPresentation.PrimaryStatus,
        presentation: FolderPhotoDetailPresentation
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(self.photoPrimaryStatusText(primary))
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if presentation.waitingOnDevice > 0 {
                Text(FoldersVocabulary.photosStatusWaiting(presentation.waitingOnDevice, isPad: self.isPad))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if presentation.unavailable > 0 {
                Text(FoldersVocabulary.photosStatusUnavailable(presentation.unavailable))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if presentation.selectedOriginals > 0 {
                Text(FoldersVocabulary.photosStatusOriginals(presentation.selectedOriginals))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if presentation.undated > 0 {
                Text(FoldersVocabulary.photosStatusUndated(presentation.undated))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.deckGround, in: ShellMetrics.cardShape)
        .overlay {
            ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("folders.detail.photos.status")
    }

    private func photoPrimaryStatusText(_ status: FolderPhotoDetailPresentation.PrimaryStatus) -> String {
        switch status {
        case .scanning: FoldersVocabulary.photosStatusScanning
        case .scanPaused: FoldersVocabulary.photosStatusScanPaused
        case .choose: FoldersVocabulary.photosStatusChoose
        case .paused: FoldersVocabulary.photosStatusPaused
        case .counts(let inJournal, let selected):
            FoldersVocabulary.photosStatusCounts(inJournal: inJournal, selected: selected)
        case .inJournalOnly(let count): FoldersVocabulary.photosStatusInJournal(count)
        case .olderScanned: FoldersVocabulary.photosStatusOlderScanned
        case .waitingNew: FoldersVocabulary.photosStatusWaitingNew
        case .noneYet: FoldersVocabulary.photosStatusNone
        }
    }

    private func photoActionButtonLabel(_ title: String) -> some View {
        Text(title)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, self.dynamicTypeSize.isAccessibilitySize ? 16 : 0)
            .padding(.vertical, self.dynamicTypeSize.isAccessibilitySize ? 4 : 0)
    }

    @ViewBuilder
    private func photoJournalActionButton(_ action: FolderPhotoDetailPresentation.JournalAction) -> some View {
        switch action {
        case .none:
            EmptyView()
        case .chooseInitial(let path):
            Button {
                self.pendingJournalOpen?.open(path: path)
            } label: {
                self.photoActionButtonLabel(FoldersVocabulary.photosChooseInJournal)
            }
            .buttonStyle(BrandProminentButtonStyle())
            .controlSize(.large)
            .frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityIdentifier("folders.detail.photos.openJournal")
        case .chooseOlder(let prominent, let path):
            if prominent {
                Button {
                    self.pendingJournalOpen?.open(path: path)
                } label: {
                    self.photoActionButtonLabel(FoldersVocabulary.photosChooseOlderInJournal)
                }
                .buttonStyle(BrandProminentButtonStyle())
                .controlSize(.large)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("folders.detail.photos.openJournal")
            } else {
                Button {
                    self.pendingJournalOpen?.open(path: path)
                } label: {
                    self.photoActionButtonLabel(FoldersVocabulary.photosChooseOlderInJournal)
                }
                .buttonStyle(BrandQuietButtonStyle())
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("folders.detail.photos.openJournal")
            }
        case .openInJournal(let path):
            Button {
                self.pendingJournalOpen?.open(path: path)
            } label: {
                self.photoActionButtonLabel(FoldersVocabulary.photosOpenJournal)
            }
            .buttonStyle(BrandQuietButtonStyle())
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityIdentifier("folders.detail.photos.openJournal")
        }
    }

    // MARK: - Facet Block

    private func facetBlock(folder: FolderRecord, engine: FoldersEngine, isSetup: Bool) -> some View {
        SourceDetailBlock(title: FoldersVocabulary.facetHeading) {
            VStack(alignment: .leading, spacing: 8) {
                let selectionBinding = Binding<String>(
                    get: { folder.facet?.name ?? "" },
                    set: { slug in
                        if slug.isEmpty {
                            engine.setFacet(folderID: folder.id, facet: nil)
                        } else if let chosen = engine.facets.first(where: { $0.name == slug }) {
                            engine.setFacet(folderID: folder.id, facet: chosen)
                        }
                    }
                )

                let availableFacets = self.facetOptions(folder: folder, engine: engine)
                Picker(FoldersVocabulary.facetHeading, selection: selectionBinding) {
                    Text(FoldersVocabulary.facetNone).tag("")
                    ForEach(availableFacets) { facet in
                        Text(facet.title).tag(facet.name)
                    }
                }
                .pickerStyle(.menu)
                .tint(.solOrangeAdaptive)
                .frame(minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("folders.detail.facet")

                if let facet = folder.facet {
                    Text(isSetup
                         ? FoldersVocabulary.facetHelpSetup(facet: facet.title)
                         : FoldersVocabulary.facetHelpActive(facet: facet.title))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(FoldersVocabulary.facetHelpNone)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if engine.facetsAvailability == .unpaired {
                    Text(FoldersVocabulary.facetUnpaired)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if engine.facetsAvailability == .offline {
                    Text(FoldersVocabulary.facetOffline)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if engine.facetsAvailability == .needsJournalUpdate {
                    Text(FoldersVocabulary.facetJournalUpdate)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("folders.detail.facetJournalUpdate")
                }
            }
        }
    }

    private func facetOptions(folder: FolderRecord, engine: FoldersEngine) -> [FolderFacet] {
        var list = engine.facets
        if let assigned = folder.facet, !list.contains(where: { $0.name == assigned.name }) {
            list.append(assigned)
        }
        return list
    }

    // MARK: - Range & Preview Block

    private func rangeAndPreviewBlock(folder: FolderRecord, engine: FoldersEngine) -> some View {
        let stored = engine.previewsByFolderID[folder.id]
        let preview = stored?.range == self.selectedRange ? stored : nil
        let isScanning = engine.isLoadingPreview(for: folder.id)

        return SourceDetailBlock(title: FoldersVocabulary.rangeHeading) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(FolderBackfillRange.allCases) { option in
                        Button {
                            self.selectedRange = option
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: self.selectedRange == option ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(self.selectedRange == option ? Color.solOrangeAdaptive : .secondary)
                                    .accessibilityHidden(true)
                                Text(FoldersVocabulary.rangeLabel(option))
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(self.selectedRange == option ? [.isSelected] : [])
                        .accessibilityIdentifier("folders.detail.range.\(option.rawValue)")
                    }
                }

                if folder.returning || self.showingOlderChooser {
                    Text(FoldersVocabulary.noRepeat)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Preview summary card (Solstone units only — never money)
                VStack(alignment: .leading, spacing: 8) {
                    Text(FoldersVocabulary.previewHeading)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if isScanning {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(FoldersVocabulary.checkingFolder)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        if preview?.failed != false {
                            Text(FoldersVocabulary.previewFailed)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Button(FoldersVocabulary.tryAgain) {
                                Task {
                                    await engine.computePreview(folderID: folder.id, range: self.selectedRange)
                                }
                            }
                            .buttonStyle(BrandQuietButtonStyle())
                            .frame(minHeight: 44)
                        } else if let preview {
                            let startText = preview.oldestMs.map { FoldersVocabulary.shortDate($0, now: self.now) }
                            let endText = preview.newestMs.map { FoldersVocabulary.shortDate($0, now: self.now) }
                            Text(FoldersVocabulary.previewHeader(count: preview.totalItems, start: startText, end: endText))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)

                            if let breakdown = FoldersVocabulary.previewBreakdown(
                                contentCount: preview.contentItems,
                                contentBytes: preview.contentBytes,
                                metaCount: preview.metadataOnlyItems
                            ) {
                                Text(breakdown)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            if preview.cloudItems > 0 {
                                Text(folder.downloadsFromCloudOn
                                     ? FoldersVocabulary.cloudPreviewOn(count: preview.cloudItems, bytes: preview.cloudBytes)
                                     : FoldersVocabulary.cloudPreviewOff(count: preview.cloudItems, bytes: preview.cloudBytes))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("folders.detail.preview.cloud")
                            }

                            if let est = preview.estimate, est.fromJournal {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(FoldersVocabulary.estimateHeading)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(FoldersVocabulary.estimateValues(
                                        segments: est.segments,
                                        days: est.days,
                                        thoughts: est.thoughts
                                    ))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    Text(FoldersVocabulary.estimateGloss)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.top, 4)
                            } else if !engine.isPaired {
                                Text(FoldersVocabulary.estimateUnpaired)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else if engine.capabilityListed == false {
                                // The facet section already says the journal needs an update.
                                EmptyView()
                            } else {
                                Text(FoldersVocabulary.estimateOffline)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    if folder.mode == .settingUp, !self.showingOlderChooser,
                       self.showsSoftwareSection(
                           folder: folder,
                           engine: engine,
                           previewExcluded: (!isScanning && preview?.failed == false) ? preview?.excludedPackages : nil
                       )
                    {
                        Divider()
                        self.softwarePackagesContent(
                            folder: folder,
                            engine: engine,
                            packages: (!isScanning && preview?.failed == false)
                                ? (preview?.excludedPackages ?? folder.excludedPackagesList)
                                : folder.excludedPackagesList,
                            inSetupPreview: true
                        )
                    }

                    Text(FoldersVocabulary.scopeNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.deckGround, in: ShellMetrics.cardShape)
                .overlay {
                    ShellMetrics.cardShape.stroke(Color.deckHairline, lineWidth: 0.5)
                }
                .accessibilityIdentifier("folders.detail.preview")

                if folder.mode == .settingUp && !folder.returning {
                    Text(FoldersVocabulary.nothingUntilConfirm)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                let totalItems = preview?.totalItems ?? 0
                let range = preview?.confirmationRange(for: self.selectedRange)
                let confirmDisabled = !folder.kinds.anySelected || isScanning || self.isConfirming || range == nil
                Button(FoldersVocabulary.confirmButton(range: self.selectedRange, totalItems: totalItems)) {
                    guard let range, self.appConfig.journalSendConfirmed else { return }
                    self.isConfirming = true
                    Task {
                        let ok = await engine.confirmFolder(folderID: folder.id, range: range)
                        self.isConfirming = false
                        if ok {
                            self.showingOlderChooser = false
                        }
                    }
                }
                .buttonStyle(BrandProminentButtonStyle())
                .controlSize(.large)
                .disabled(confirmDisabled)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("folders.detail.confirm")
            }
        }
    }

    // MARK: - Software Packages Block

    private func showsSoftwareSection(
        folder: FolderRecord,
        engine: FoldersEngine,
        previewExcluded: [String]? = nil
    ) -> Bool {
        let excluded = previewExcluded ?? folder.excludedPackagesList
        return folder.mode != .off
            && (folder.includesSoftwarePackages
                || !excluded.isEmpty
                || engine.isRecheckingSoftwarePackages(for: folder.id))
    }

    private func softwarePackagesBlock(folder: FolderRecord, engine: FoldersEngine) -> some View {
        let heading = folder.includesSoftwarePackages
            ? FoldersVocabulary.softwareHeading
            : FoldersVocabulary.softwareLeftOut
        return SourceDetailBlock(title: heading, titleIdentifier: "folders.detail.software.section") {
            self.softwarePackagesContent(
                folder: folder,
                engine: engine,
                packages: folder.excludedPackagesList,
                inSetupPreview: false
            )
        }
    }

    private func softwarePackagesContent(
        folder: FolderRecord,
        engine: FoldersEngine,
        packages: [String],
        inSetupPreview: Bool
    ) -> some View {
        let visiblePackages = (packages.count <= 4 || self.expandedSoftwarePackages)
            ? packages
            : Array(packages.prefix(3))
        let showStaysNote = !folder.includesSoftwarePackages && (folder.returning || !inSetupPreview)

        return VStack(alignment: .leading, spacing: 8) {
            if inSetupPreview && !folder.includesSoftwarePackages {
                Text(FoldersVocabulary.softwareLeftOut)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }

            if !folder.includesSoftwarePackages && !visiblePackages.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(visiblePackages, id: \.self) { path in
                        Text(path)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if packages.count >= 5 && !self.expandedSoftwarePackages {
                        Button(FoldersVocabulary.softwareShowAll(packages.count)) {
                            self.expandedSoftwarePackages = true
                        }
                        .buttonStyle(.plain)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.solOrangeAdaptive)
                        .frame(minHeight: 44, alignment: .leading)
                        .accessibilityIdentifier("folders.detail.software.showAll")
                    }
                }
            }

            Toggle(FoldersVocabulary.softwareToggle, isOn: Binding(
                get: { folder.includesSoftwarePackages },
                set: { wantsOn in
                    if wantsOn {
                        if inSetupPreview {
                            Task {
                                await engine.setIncludeSoftwarePackages(folderID: folder.id, on: true)
                                await engine.computePreview(folderID: folder.id, range: self.selectedRange)
                            }
                        } else {
                            self.showingSoftwareConfirm = true
                        }
                    } else {
                        Task {
                            await engine.setIncludeSoftwarePackages(folderID: folder.id, on: false)
                            if folder.mode == .settingUp || self.showingOlderChooser {
                                await engine.computePreview(folderID: folder.id, range: self.selectedRange)
                            }
                        }
                    }
                }
            ))
            .tint(.solOrange)
            .frame(minHeight: 44)
            .accessibilityIdentifier("folders.detail.software.toggle")

            Text(folder.includesSoftwarePackages
                 ? FoldersVocabulary.softwareOnNote
                 : FoldersVocabulary.softwareOffNote)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if showStaysNote {
                Text(FoldersVocabulary.softwareStaysNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier(inSetupPreview ? "folders.detail.software.section" : "folders.detail.software.content")
    }

    // MARK: - iCloud Block

    private func showsCloudBlock(folder: FolderRecord, engine: FoldersEngine) -> Bool {
        folder.isCloudProvider
            || folder.downloadsFromCloudOn
            || (folder.cloudWaiting ?? 0) > 0
            || (engine.previewsByFolderID[folder.id]?.cloudItems ?? 0) > 0
    }

    private func cloudBlock(folder: FolderRecord, engine: FoldersEngine) -> some View {
        let waiting = folder.cloudWaiting ?? 0
        return SourceDetailBlock(title: FoldersVocabulary.cloudHeading) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(FoldersVocabulary.cloudToggle, isOn: Binding(
                    get: { folder.downloadsFromCloudOn },
                    set: { wantsOn in
                        if wantsOn {
                            // Turning it on downloads: say what happens first.
                            self.showingCloudConfirm = true
                        } else {
                            Task {
                                await engine.setDownloadsFromCloud(folderID: folder.id, on: false)
                                if folder.mode == .settingUp || self.showingOlderChooser {
                                    await engine.computePreview(folderID: folder.id, range: self.selectedRange)
                                }
                            }
                        }
                    }
                ))
                .tint(.solOrange)
                .frame(minHeight: 44)
                .accessibilityIdentifier("folders.detail.cloud.toggle")

                if folder.mode != .settingUp && waiting > 0 {
                    Text(folder.downloadsFromCloudOn
                         ? FoldersVocabulary.cloudDownloading(waiting)
                         : FoldersVocabulary.cloudWaitingOff(waiting))
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("folders.detail.cloud.status")
                }

                Text(folder.downloadsFromCloudOn
                     ? FoldersVocabulary.cloudOnNote(isPad: self.isPad)
                     : FoldersVocabulary.cloudOffNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func cloudConfirmMessage(folder: FolderRecord, engine: FoldersEngine) -> String {
        let body = FoldersVocabulary.cloudConfirmBody(isPad: self.isPad)
        guard let bytes = engine.previewsByFolderID[folder.id]?.cloudBytes, bytes > 0 else { return body }
        return body + "\n\n" + FoldersVocabulary.cloudConfirmSize(bytes: bytes)
    }

    // MARK: - Facts Block

    private func factsBlock(folder: FolderRecord) -> some View {
        SourceDetailBlock(title: FoldersVocabulary.label) {
            VStack(alignment: .leading, spacing: 10) {
                Text(FoldersVocabulary.oneIntro(folder: folder.name))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(FoldersVocabulary.staysFact)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(folder.kinds.other ? FoldersVocabulary.otherOnFact : FoldersVocabulary.otherOffFact)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let overlap = folder.overlap {
                    Text(FoldersVocabulary.overlapFact(overlap))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("folders.detail.overlapFact")
                }

                Divider()

                LabeledContent(
                    SourceIntakePhrases.soFar,
                    value: folder.itemsTakenIn > 0
                        ? FoldersVocabulary.itemCount(folder.itemsTakenIn)
                        : SourceIntakePhrases.nothingYet
                )
                .font(.footnote)

                if let lastTakenMs = folder.lastTakenInMs {
                    let date = Date(timeIntervalSince1970: Double(lastTakenMs) / 1_000.0)
                    LabeledContent(
                        SourceIntakePhrases.lastTakenIn,
                        value: SourceIntakeFormat.relative(date, now: self.now, calendar: .current)
                    )
                    .font(.footnote)
                }

                if let checkedMs = folder.lastCheckedMs {
                    let date = Date(timeIntervalSince1970: Double(checkedMs) / 1_000.0)
                    LabeledContent(
                        FoldersVocabulary.lastCheckedLabel,
                        value: SourceIntakeFormat.relative(date, now: self.now, calendar: .current)
                    )
                    .font(.footnote)
                }
            }
        }
    }

    // MARK: - Quiet Remove Footer

    private func removeFooter(folder: FolderRecord) -> some View {
        Button(role: .destructive) {
            self.showingRemoveDialog = true
        } label: {
            Text(FoldersVocabulary.remove)
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .accessibilityIdentifier("folders.detail.remove")
    }
}
