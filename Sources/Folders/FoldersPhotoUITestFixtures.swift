// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#if DEBUG
import Foundation
import SolstonePhotosCore

/// Synthetic folder-photo UI-test fixtures registered via `FoldersEngine.uiTestPhotoStateHandler`.
@MainActor
enum FoldersPhotoUITestFixtures {
    static func apply(engine: FoldersEngine, mode: String) -> Bool {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstone-ui-test-folder-photos", isDirectory: true)
        func makeDir(_ name: String) -> String {
            let dir = base.appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.path
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)

        switch mode {
        case "photos-legacy":
            let folder = FolderRecord(
                id: "field-notes-legacy",
                name: "field notes",
                displayLabel: "field notes",
                bookmarkData: nil,
                canonicalPath: makeDir("field-notes"),
                mode: .on,
                returning: true,
                kinds: .allOn,
                itemsTakenIn: 34,
                lastTakenInMs: nowMs - 12 * 60 * 1_000,
                lastCheckedMs: nowMs - 60 * 1_000
            )
            engine.seedUITestFolderPhotoState(
                folders: [folder],
                capabilityListed: true,
                folderPhotosCapabilityListed: false,
                photoStates: [:]
            )
            return true

        case "photos-setup":
            let folder = FolderRecord(
                id: "trip-photos-setup",
                name: "trip photos",
                displayLabel: "trip photos",
                bookmarkData: nil,
                canonicalPath: makeDir("trip-photos"),
                mode: .settingUp,
                returning: false,
                kinds: .allOn,
                photoPathOptedIn: true,
                photoHistoryOptedIn: false,
                keepOriginals: false,
                photoInterpretation: .mixed
            )
            engine.seedUITestFolderPhotoState(
                folders: [folder],
                capabilityListed: true,
                folderPhotosCapabilityListed: true,
                photoStates: [:]
            )
            return true

        case "photos-states":
            let optInOff = FolderRecord(
                id: "project-files-off",
                name: "project files",
                displayLabel: "project files",
                bookmarkData: nil,
                canonicalPath: makeDir("project-files"),
                mode: .on,
                returning: true,
                kinds: .allOn,
                itemsTakenIn: 19,
                lastTakenInMs: nowMs - 20 * 60 * 1_000,
                lastCheckedMs: nowMs - 60 * 1_000,
                photoPathOptedIn: false,
                photoHistoryOptedIn: false,
                keepOriginals: false,
                photoInterpretation: .mixed
            )

            let futureOnly = FolderRecord(
                id: "studio-docs-future",
                name: "studio docs",
                displayLabel: "studio docs",
                bookmarkData: nil,
                canonicalPath: makeDir("studio-docs"),
                mode: .on,
                returning: true,
                kinds: .allOn,
                itemsTakenIn: 27,
                lastTakenInMs: nowMs - 10 * 60 * 1_000,
                lastCheckedMs: nowMs - 60 * 1_000,
                photoPathOptedIn: true,
                photoHistoryOptedIn: false,
                keepOriginals: false,
                photoInterpretation: .mixed
            )
            var futureState = FolderPhotoSyncState()
            futureState.optInExistingFolder(existing: [(relPath: "2024/beach.jpg", inode: nil)])
            futureState.lastStatus = PhotoCollectionStatus(
                collection: .folder(deviceCID: "dev-ios-synth", folderID: futureOnly.id),
                displayName: futureOnly.name,
                state: "on",
                substate: "steady",
                upgradeState: .sharedPhotoPathActive,
                counts: PhotoCollectionCounts(),
                historyEstimates: ["none": PhotoCollectionHistoryEstimate(covered: true)]
            )

            let freshNewOnly = FolderRecord(
                id: "camera-drop-newonly",
                name: "camera drop",
                displayLabel: "camera drop",
                bookmarkData: nil,
                canonicalPath: makeDir("camera-drop"),
                mode: .on,
                returning: false,
                kinds: .allOn,
                itemsTakenIn: 11,
                lastTakenInMs: nowMs - 8 * 60 * 1_000,
                lastCheckedMs: nowMs - 60 * 1_000,
                photoPathOptedIn: true,
                photoHistoryOptedIn: false,
                keepOriginals: false,
                photoInterpretation: .mixed
            )
            var freshNewOnlyState = FolderPhotoSyncState()
            freshNewOnlyState.scanCompleted = true
            freshNewOnlyState.needsFullScan = false
            freshNewOnlyState.olderPhotoHistoryScanRequested = false
            freshNewOnlyState.lastStatus = PhotoCollectionStatus(
                collection: .folder(deviceCID: "dev-ios-synth", folderID: freshNewOnly.id),
                displayName: freshNewOnly.name,
                state: "on",
                substate: "steady",
                upgradeState: .sharedPhotoPathActive,
                counts: PhotoCollectionCounts(selected: 0, inJournal: 0),
                historyEstimates: [
                    "none": PhotoCollectionHistoryEstimate(covered: true),
                    "1y": PhotoCollectionHistoryEstimate(
                        covered: false,
                        days: 18,
                        deltaDays: 18,
                        deltaPhotos: 42,
                        deltaSegments: 18,
                        deltaThoughts: 42,
                        photos: 42,
                        segments: 18,
                        thoughts: 42
                    ),
                ]
            )

            let scanning = FolderRecord(
                id: "studio-docs-scanning",
                name: "studio scanning",
                displayLabel: "studio scanning",
                bookmarkData: nil,
                canonicalPath: makeDir("studio-scanning"),
                mode: .on,
                returning: true,
                kinds: .allOn,
                itemsTakenIn: 27,
                photoPathOptedIn: true,
                photoHistoryOptedIn: false,
                keepOriginals: false,
                photoInterpretation: .mixed
            )
            var scanningState = FolderPhotoSyncState()
            scanningState.olderPhotoHistoryScanRequested = true
            scanningState.scanCompleted = false
            scanningState.needsFullScan = true
            scanningState.lastStatus = PhotoCollectionStatus(
                collection: .folder(deviceCID: "dev-ios-synth", folderID: scanning.id),
                displayName: scanning.name,
                state: "setting_up",
                substate: "scanning",
                upgradeState: .sharedPhotoPathActive
            )

            let olderScanned = FolderRecord(
                id: "studio-docs-scanned",
                name: "studio scanned",
                displayLabel: "studio scanned",
                bookmarkData: nil,
                canonicalPath: makeDir("studio-scanned"),
                mode: .on,
                returning: true,
                kinds: .allOn,
                itemsTakenIn: 27,
                photoPathOptedIn: true,
                photoHistoryOptedIn: false,
                keepOriginals: false,
                photoInterpretation: .mixed
            )
            var olderScannedState = FolderPhotoSyncState()
            olderScannedState.olderPhotoHistoryScanRequested = true
            olderScannedState.scanCompleted = true
            olderScannedState.needsFullScan = false
            olderScannedState.needsWalkBeforeFullScan = false
            olderScannedState.pendingRange = nil
            olderScannedState.lastStatus = PhotoCollectionStatus(
                collection: .folder(deviceCID: "dev-ios-synth", folderID: olderScanned.id),
                displayName: olderScanned.name,
                state: "on",
                substate: "steady",
                upgradeState: .sharedPhotoPathActive,
                counts: PhotoCollectionCounts(selected: 0, inJournal: 0),
                historyEstimates: [
                    "none": PhotoCollectionHistoryEstimate(covered: true),
                    "1y": PhotoCollectionHistoryEstimate(
                        covered: false,
                        days: 22,
                        deltaDays: 22,
                        deltaPhotos: 65,
                        deltaSegments: 22,
                        deltaThoughts: 65,
                        photos: 65,
                        segments: 22,
                        thoughts: 65
                    ),
                ]
            )

            let chooseInitial = FolderRecord(
                id: "trip-photos-choose",
                name: "trip choose",
                displayLabel: "trip choose",
                bookmarkData: nil,
                canonicalPath: makeDir("trip-choose"),
                mode: .on,
                returning: false,
                kinds: .allOn,
                itemsTakenIn: 14,
                photoPathOptedIn: true,
                photoHistoryOptedIn: false,
                keepOriginals: false,
                photoInterpretation: .mixed
            )
            var chooseState = FolderPhotoSyncState()
            chooseState.scanCompleted = true
            chooseState.needsFullScan = false
            chooseState.lastStatus = PhotoCollectionStatus(
                collection: .folder(deviceCID: "dev-ios-synth", folderID: chooseInitial.id),
                displayName: chooseInitial.name,
                state: "setting_up",
                substate: "choose",
                upgradeState: .pendingChoice
            )

            let richSteady = FolderRecord(
                id: "family-archive-rich",
                name: "family archive",
                displayLabel: "family archive",
                bookmarkData: nil,
                canonicalPath: makeDir("family-archive"),
                mode: .on,
                returning: true,
                kinds: .allOn,
                itemsTakenIn: 52,
                lastTakenInMs: nowMs - 5 * 60 * 1_000,
                lastCheckedMs: nowMs - 60 * 1_000,
                photoPathOptedIn: true,
                photoHistoryOptedIn: true,
                keepOriginals: true,
                photoInterpretation: .personalPhotoCollection
            )
            var richState = FolderPhotoSyncState()
            richState.scanCompleted = true
            richState.needsFullScan = false
            richState.lastStatus = PhotoCollectionStatus(
                collection: .folder(deviceCID: "dev-ios-synth", folderID: richSteady.id),
                displayName: richSteady.name,
                state: "on",
                substate: "bringing_in",
                upgradeState: .sharedPhotoPathActive,
                counts: PhotoCollectionCounts(
                    selected: 48,
                    inJournal: 39,
                    waitingOnDevice: 7,
                    unavailable: 2,
                    undated: 5,
                    selectedOriginals: 12
                ),
                recognizedExport: PhotoRecognizedExportHint(
                    kind: "google_takeout",
                    marker: "Takeout/Google Photos"
                )
            )

            engine.seedUITestFolderPhotoState(
                folders: [
                    optInOff,
                    futureOnly,
                    freshNewOnly,
                    scanning,
                    olderScanned,
                    chooseInitial,
                    richSteady,
                ],
                capabilityListed: true,
                folderPhotosCapabilityListed: true,
                photoStates: [
                    futureOnly.id: futureState,
                    freshNewOnly.id: freshNewOnlyState,
                    scanning.id: scanningState,
                    olderScanned.id: olderScannedState,
                    chooseInitial.id: chooseState,
                    richSteady.id: richState,
                ]
            )
            return true

        default:
            return false
        }
    }
}
#endif
