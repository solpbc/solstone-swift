// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import SolstonePhotosCore

nonisolated extension PhotosSourceState {
    var appSourceState: SourceState {
        switch self {
        case .off: .off
        case .enrolling: .enrolling
        case .readyToSetUp: .readyToSetUp
        case .checking: .checking
        case .active: .active
        case .paused: .paused
        case .needsAttention: .needsAttention
        }
    }
}

nonisolated extension PhotosTileControl {
    var appTileControl: HomeSourceTileControl {
        switch self {
        case .none: .none
        case .toggle: .toggle
        }
    }
}

nonisolated extension PhotosDiagnosticSeverity {
    var appDiagnosticSeverity: DiagnosticSeverity {
        switch self {
        case .info: .info
        case .warning: .warning
        case .error: .error
        }
    }
}

nonisolated extension PhotosLibraryViewState {
    static func resolve(
        paired: Bool,
        access: PhotosAccessState,
        capability: PhotosLibraryEngine.CapabilityState,
        document: PhotosLibraryDocument,
        isScanning: Bool,
        scanChecked: Int,
        scanTotal: Int,
        journal: PhotosJournalDashboardSummary?,
        lastPromptResult: PhotosAccessState?,
        locale: Locale = .current,
        now: Date = Date(),
        persistentErrorThreshold: Int = 3,
        persistentErrorAgeSeconds: TimeInterval = 24 * 60 * 60
    ) -> Self {
        Self.resolve(
            paired: paired,
            access: access,
            capability: capability,
            document: document,
            isScanning: isScanning,
            scanChecked: scanChecked,
            scanTotal: scanTotal,
            journal: journal,
            lastPromptResult: lastPromptResult,
            vocabulary: PhotosVocabulary.shared,
            locale: locale,
            now: now,
            persistentErrorThreshold: persistentErrorThreshold,
            persistentErrorAgeSeconds: persistentErrorAgeSeconds
        )
    }
}

@MainActor
extension PhotosLibraryEngine {
    convenience init(
        media: any PhotosLibraryMediaAccess,
        store: PhotosLibraryStore,
        transport: any PhotosLibraryTransport,
        intake: SourceIntakeStore?,
        deviceNameProvider: @escaping @MainActor () -> String = { "iPhone" },
        deviceKind: String = "iphone",
        allowICloudDownload: Bool = true,
        outbox: (any PhotosOutbox)? = nil,
        grantTiming: PhotosGrantTiming = PhotosGrantTiming(),
        discoveryTiming: PhotosDiscoveryTiming = PhotosDiscoveryTiming(),
        diagnosticLog: (@MainActor (DiagnosticSeverity, String, String?) -> Void)? = nil
    ) {
        let recorded: (@MainActor (String, Date) -> Void)? = if let intake {
            { @MainActor assetID, now in
                intake.recordPhoto(assetID: assetID, now: now)
            }
        } else {
            nil
        }
        let logAdapter: (@MainActor (PhotosDiagnosticSeverity, String, String?) -> Void)? = if let diagnosticLog {
            { @MainActor sev, msg, detail in
                diagnosticLog(sev.appDiagnosticSeverity, msg, detail)
            }
        } else {
            nil
        }
        self.init(
            media: media,
            store: store,
            transport: transport,
            onPhotoRecorded: recorded,
            deviceNameProvider: deviceNameProvider,
            deviceKind: deviceKind,
            allowICloudDownload: allowICloudDownload,
            outbox: outbox,
            grantTiming: grantTiming,
            discoveryTiming: discoveryTiming,
            diagnosticLog: logAdapter,
            loggerSubsystem: "app.solstone.swift"
        )
    }

    func viewState(locale: Locale = .current) -> PhotosLibraryViewState {
        self.viewState(vocabulary: PhotosVocabulary.shared, locale: locale)
    }

    func noteOutboxDelivered(assetID: String?, successKind: TransferSuccessKind) {
        self.noteOutboxDelivered(assetID: assetID, outcome: successKind.photosDeliveryOutcome)
    }
}

@MainActor
@Observable
final class PhotosLibrarySourceHandle {
    let source: PhotosLibraryEngine

    init(source: PhotosLibraryEngine) {
        self.source = source
    }
}

@MainActor
func makePhotosSource(_ source: PhotosLibraryEngine) -> Source {
    let view = source.viewState()
    return Source(
        id: PhotosLibraryWire.sourceKey,
        displayName: PhotosVocabulary.label,
        kind: .photos,
        state: view.sourceState.appSourceState,
        isJournalPaired: source.isPaired(),
        activeSubtext: PhotosVocabulary.tileSteady,
        subtextOverride: view.tileSubtext,
        attention: view.sourceState == .needsAttention ? view.pageReason.map { SourceAttention(message: $0) } : nil,
        pendingStatus: .nonePending,
        showsSubtext: view.showsTileSubtext
    )
}

@MainActor
func photosTileControl(_ source: PhotosLibraryEngine) -> HomeSourceTileControl {
    source.viewState().tileControl.appTileControl
}

@MainActor
func setPhotosTile(_ source: PhotosLibraryEngine, on: Bool) async {
    if on {
        await source.resume()
    } else {
        await source.pauseWithJournalSync()
    }
}
