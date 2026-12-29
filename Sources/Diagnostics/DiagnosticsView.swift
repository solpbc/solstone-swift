// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import os

private let diagnosticsUploadLog = Logger(subsystem: "app.solstone.swift", category: "upload")

private struct FailedReconcileKey: Equatable, Sendable {
    let rawFailed: Int
    let failedRepresented: Int
}

struct DiagnosticsView: View {
    @Environment(DiagnosticLog.self) private var log
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(ConnectionSyncModel.self) private var connectionSyncModel
    @Environment(MobileSegmentUploader.self) private var mobileSegmentUploader
    @Environment(MobileSegmentTransferHolder.self) private var mobileSegmentTransferHolder
    @Environment(WatchUploaderHolder.self) private var watchUploaderHolder
    @Environment(ShareTransferHolder.self) private var shareTransferHolder
    @Environment(CalendarTransferHolder.self) private var calendarTransferHolder: CalendarTransferHolder?

    @State private var enabledCategories: Set<DiagnosticCategory> = Set(DiagnosticCategory.allCases)
    @State private var expandedEventID: UUID?
    @State private var justCopied = false
    @State private var copyTask: Task<Void, Never>?
    @State private var problemsOnly = false
    @State private var lastSynced: Date?
    @State private var lastReconcileKey: FailedReconcileKey?
    @State private var lifecycleMigration = OnThisPhoneMigration(
        onThisPhone: 0,
        needsAttention: 0
    )

    private var failedTotal: Int {
        uploadFailedTotal(
            mobileSegment: self.mobileSegmentTransferHolder,
            watch: self.watchUploaderHolder,
            share: self.shareTransferHolder
        )
    }

    private var filteredEvents: [DiagnosticEvent] {
        Array(self.log.events.filter { event in
            DiagnosticsEventFilter.matches(
                event,
                categories: self.enabledCategories,
                problemsOnly: self.problemsOnly
            )
        }.reversed())
    }

    var body: some View {
        PaneList {
            self.lifecycleSection(migration: self.lifecycleMigration)
            self.journalLinkSection
            self.eventRows
        }
        .navigationTitle(AppStrings.ios_home_watchdiagnosticsblocktitle())
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        self.copySnapshot()
                    } label: {
                        if self.justCopied {
                            Label(AppStrings.ios_diagnostics_copied(), systemImage: "checkmark")
                        } else {
                            Label(AppStrings.ios_diagnostics_body(), systemImage: "doc.on.doc")
                        }
                    }

                    ShareLink(
                        item: DiagnosticsExportItem(build: self.buildExportFile),
                        preview: SharePreview("solstone-diagnostics.txt")
                    ) {
                        Label(AppStrings.ios_diagnostics_body2(), systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button {
                        self.problemsOnly.toggle()
                    } label: {
                        Label(
                            AppStrings.ios_diagnostics_body4(),
                            systemImage: self.problemsOnly ? "checkmark.circle.fill" : "circle"
                        )
                    }

                    Divider()

                    ForEach(DiagnosticCategory.allCases, id: \.self) { category in
                        Button {
                            if self.enabledCategories.contains(category) {
                                self.enabledCategories.remove(category)
                            } else {
                                self.enabledCategories.insert(category)
                            }
                        } label: {
                            Label(
                                category.displayLabel,
                                systemImage: self.enabledCategories.contains(category) ? "checkmark.circle.fill" : "circle"
                            )
                        }
                    }
                } label: {
                    PaneBarIcon(systemName: "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel(AppStrings.ios_diagnostics_body3())
            }
        }
        .task {
            await self.refreshLifecycle()
        }
        .onDisappear {
            self.copyTask?.cancel()
        }
    }

    @ViewBuilder
    private var journalLinkSection: some View {
        let events = self.log.recentJournalLinkEvents()
        if !events.isEmpty {
            Section(paneTitle: AppStrings.ios_diagnostics_journallinksection()) {
                ForEach(events) { event in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(event.kind.summary)
                            .font(.subheadline)
                        Text(event.kind.detail)
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Text(event.timestamp, format: .dateTime.year().month().day().hour().minute().second())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)
                    }
                    .accessibilityIdentifier("diagnostics.journalLink.\(event.kind.rawValue)")
                }
            }
        }
    }

    @ViewBuilder
    private var eventRows: some View {
        if self.log.events.isEmpty && self.log.recentJournalLinkEvents().isEmpty {
            Section {
                self.emptyEventsView
            }
        } else {
            ForEach(self.filteredEvents) { event in
                self.eventRow(event)
            }
        }
    }

    private var emptyEventsView: some View {
        ContentUnavailableView {
            Label(AppStrings.ios_diagnostics_emptyeventsview(), systemImage: "clock")
        } description: {
            Text(AppStrings.ios_diagnostics_emptyeventsview2())
        }
    }

    private func eventRow(_ event: DiagnosticEvent) -> some View {
        EventRow(
            event: event,
            isExpanded: self.expandedEventID == event.id,
            onTap: {
                withAnimation {
                    if self.expandedEventID == event.id {
                        self.expandedEventID = nil
                    } else {
                        self.expandedEventID = event.id
                    }
                }
            }
        )
    }

    private func lifecycleSection(migration: OnThisPhoneMigration) -> some View {
        return Section(paneTitle: SourceVocabulary.onThisPhone) {
            LabeledContent(SourceVocabulary.waitingToSync, value: "\(migration.backlog)")
                .accessibilityIdentifier("diagnostics.lifecycle.waitingToSync")
            LabeledContent(
                SourceVocabulary.yourJournalSection,
                value: self.connectionSyncModel.status.statusLine
            )
            .accessibilityIdentifier("diagnostics.lifecycle.yourJournal")
            LabeledContent(SourceVocabulary.lastSyncedLabel, value: self.lastSyncedValue)
                .accessibilityIdentifier("diagnostics.lifecycle.lastSynced")
        }
        .accessibilityIdentifier("diagnostics.lifecycle")
    }

    private var lastSyncedValue: String {
        guard let lastSynced = self.lastSynced else { return "—" }
        return SourceVocabulary.probeRelativeLabel(secondsAgo: Date().timeIntervalSince(lastSynced))
    }

    private func copySnapshot() {
        self.copyTask?.cancel()
        self.copyTask = Task {
            UIPasteboard.general.string = await diagnosticsReport(
                log: self.log,
                tunnel: self.tunnelManager,
                mobileSegment: self.mobileSegmentTransferHolder,
                watch: self.watchUploaderHolder,
                share: self.shareTransferHolder,
                calendar: self.calendarTransferHolder,
                now: Date()
            )
            // Said once the text is on the pasteboard, never before.
            if UserSettings.haptics {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            withAnimation(.easeInOut) {
                self.justCopied = true
            }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                withAnimation(.easeInOut) {
                    self.justCopied = false
                }
            }
        }
    }

    /// Built when the owner shares, so the file says what is true at that moment.
    private var buildExportFile: @MainActor @Sendable () async -> URL? {
        { [log = self.log, tunnel = self.tunnelManager, mobile = self.mobileSegmentTransferHolder,
           watch = self.watchUploaderHolder, share = self.shareTransferHolder, calendar = self.calendarTransferHolder] in
            await diagnosticsExportFile(
                log: log, tunnel: tunnel, mobileSegment: mobile, watch: watch,
                share: share, calendar: calendar, now: Date()
            )
        }
    }

    private func refreshLifecycle() async {
        while !Task.isCancelled {
            let snapshot = await OnThisPhoneSnapshotAggregator.snapshot(
                share: self.shareTransferHolder,
                mobileSegmentUploader: self.mobileSegmentUploader,
                transferEngine: self.mobileSegmentTransferHolder.transferEngine
            )
            let migration = onThisPhoneMigration(snapshot: snapshot)
            self.lifecycleMigration = migration
            let rawFailed = self.failedTotal
            if rawFailed > migration.failedRepresented {
                let key = FailedReconcileKey(
                    rawFailed: rawFailed,
                    failedRepresented: migration.failedRepresented
                )
                if self.lastReconcileKey != key {
                    let delta = rawFailed - migration.failedRepresented
                    diagnosticsUploadLog.info("on-this-phone failed count mismatch raw=\(rawFailed, privacy: .public) represented=\(migration.failedRepresented, privacy: .public) delta=\(delta, privacy: .public)")
                    self.lastReconcileKey = key
                }
            } else {
                self.lastReconcileKey = nil
            }
            self.lastSynced = lastCaptureSyncedAt(
                mobileSegment: self.mobileSegmentTransferHolder,
                watch: self.watchUploaderHolder
            )
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

private struct EventRow: View {
    let event: DiagnosticEvent
    let isExpanded: Bool
    let onTap: () -> Void

    private var relativeTime: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: self.event.timestamp, relativeTo: Date()).latinDigits
    }

    private var categoryIconName: String {
        switch self.event.category {
        case .tunnel: "antenna.radiowaves.left.and.right"
        case .network: "wifi"
        case .upload: "arrow.up.circle"
        case .journal: "book.pages"
        case .diagnostics: "doc.text.magnifyingglass"
        }
    }

    private var normalCategoryColor: Color {
        switch self.event.category {
        case .tunnel: .orange
        case .network: .gray
        case .upload: .green
        case .journal: .blue
        case .diagnostics: .teal
        }
    }

    private var iconTint: Color {
        switch self.event.severity.rowEmphasis {
        case .normal:
            self.normalCategoryColor
        case .warning:
            .orange
        case .error:
            .red
        }
    }

    private var severityText: String {
        switch self.event.severity {
        case .info:
            AppStrings.ios_diagnosticsview_info()
        case .warning:
            AppStrings.ios_diagnosticsview_warning()
        case .error:
            AppStrings.ios_diagnosticsview_error()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: self.categoryIconName)
                    .font(.body)
                    .foregroundStyle(self.iconTint)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(width: 20)
                Text(self.event.message)
                    .font(.subheadline)
                    .lineLimit(self.isExpanded ? nil : 1)
                Spacer()
                Text(self.relativeTime)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if self.isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    Text(self.event.timestamp, format: .dateTime.year().month().day().hour().minute().second())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Text(AppStrings.ios_diagnostics_body5("\(self.severityText)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let detail = self.event.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.leading, 28)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: self.onTap)
        .accessibilityLabel(AppStrings.ios_presentation_diagnosticsview_n26("\(self.event.category.displayLabel)", "\(self.event.message)", "\(self.relativeTime)"))
        .accessibilityHint(self.isExpanded ? AppStrings.ios_diagnostics_body7_native() : AppStrings.ios_diagnosticsview_taptoexpanddetails())
    }
}

/// The diagnostics export, built when the owner shares it.
nonisolated struct DiagnosticsExportItem: Transferable, Sendable {
    let build: @MainActor @Sendable () async -> URL?

    nonisolated static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { item in
            guard let url = await item.build() else { throw CocoaError(.fileWriteUnknown) }
            return SentTransferredFile(url)
        }
    }
}
