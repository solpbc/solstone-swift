// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

/// Lightweight projection of `GET /app/sources/photos/api/state` read by the iPhone app.
nonisolated struct PhotosJournalDashboardSummary: Codable, Equatable, Sendable {
    struct Choice: Codable, Equatable, Sendable {
        let range: String?
        let canWiden: Bool

        enum CodingKeys: String, CodingKey {
            case range
            case canWiden = "can_widen"
        }
    }

    struct Progress: Codable, Equatable, Sendable {
        var chosenTotal: Int
        var arrived: Int
        var inJournal: Int
        var waitingOnPhone: Int
        var transferred: Int?
        var pendingAnalysis: Int?

        enum CodingKeys: String, CodingKey {
            case chosenTotal = "chosen_total"
            case arrived, transferred
            case pendingAnalysis = "pending_analysis"
            case inJournal = "in_journal"
            case waitingOnPhone = "waiting_on_phone"
        }
    }

    struct Scan: Codable, Equatable, Sendable {
        let itemsChecked: Int
        let itemsTotal: Int
        let paused: Bool

        enum CodingKeys: String, CodingKey {
            case itemsChecked = "items_checked"
            case itemsTotal = "items_total"
            case paused
        }
    }

    let state: String
    let substate: String
    let attentionReason: String?
    let choice: Choice
    var progress: Progress
    let scan: Scan

    enum CodingKeys: String, CodingKey {
        case state
        case substate
        case attentionReason = "attention_reason"
        case choice
        case progress
        case scan
    }

    /// Apply the same keep / staged-face-check rules as the journal's dashboard.
    /// A duplicate has no known delta against our snapshot (another device may
    /// have landed it), so the caller reads the authoritative state in that case.
    mutating func applyReceipt(_ receipt: PhotosCopyReceipt, reasonKind: String, range: String?) -> Bool {
        guard self.state == "on", self.substate == "bringing_in", self.choice.range == range,
              self.progress.waitingOnPhone > 0 else { return false }
        switch (reasonKind, receipt) {
        case (_, .received):
            guard let transferred = self.progress.transferred,
                  let pending = self.progress.pendingAnalysis else { return false }
            self.progress.transferred = transferred + 1
            self.progress.pendingAnalysis = pending + 1
        case (_, .leftOut) where self.progress.transferred != nil,
             (_, .landed) where self.progress.transferred != nil:
            // A raw-capable journal can return a final disposition on a replay.
            // Its snapshot determines whether this transfer was already counted.
            return false
        case ("keep", .landed), ("others_face_check", .landed):
            self.progress.arrived += 1
            self.progress.inJournal += 1
        case ("keep", .gone), ("keep", .leftOut(reason: "noise")):
            self.progress.arrived += 1
        case ("others_face_check", .gone), ("others_face_check", .leftOut(reason: "others_no_face_match")),
             ("others_face_check", .leftOut(reason: "noise")):
            self.progress.chosenTotal -= 1
        case (_, .icloudWaiting), (_, .deferred):
            return true
        default:
            return false
        }
        self.progress.waitingOnPhone -= 1
        return true
    }

    /// The journal's smart-album guard: it could not confirm which photos the owner took,
    /// so it stopped choosing rather than miss any.
    var isAlbumCheckHold: Bool {
        self.state == "needs_attention"
            && (self.substate == "album_contract_error" || self.attentionReason == "smart_album_contract_failed")
    }
}

/// Pure presentation model for the Photos Library tile and detail page.
nonisolated struct PhotosLibraryViewState: Equatable, Sendable {
    enum PrimaryAction: Equatable, Sendable {
        case none
        case turnOn
        case scanLibrary
        case chooseInJournal
        case openSettings
        case checkNow
    }

    let sourceState: SourceState
    let tileSubtext: String?
    let showsTileSubtext: Bool
    let tileControl: HomeSourceTileControl
    let pageSubline: String?
    let pageReason: String?
    let primaryAction: PrimaryAction
    let showsAlreadyGrantedLine: Bool
    let showsPauseResume: Bool
    let isPaused: Bool
    let showsOpenJournalDoor: Bool
    let showsWaitingForJournalUpdate: Bool

    static func isPersistentDiscoveryFailure(
        document: PhotosLibraryDocument,
        now: Date = Date(),
        failureThreshold: Int = 3,
        ageThreshold: TimeInterval = 24 * 60 * 60
    ) -> Bool {
        guard document.discoveryError != nil else { return false }
        if document.discoveryFailureCount >= failureThreshold { return true }
        if document.pendingRecoveryScan, let next = document.nextFullRescanAllowedAt, now < next {
            return true
        }
        if let since = document.discoveryErrorSince, now.timeIntervalSince(since) >= ageThreshold {
            return true
        }
        return false
    }

    static func resolve(
        paired: Bool,
        access: ScreenshotsAccess,
        capability: PhotosLibraryEngine.CapabilityState,
        document: PhotosLibraryDocument,
        isScanning: Bool,
        scanChecked: Int,
        scanTotal: Int,
        journal: PhotosJournalDashboardSummary?,
        lastPromptResult: ScreenshotsAccess?,
        locale: Locale = .current,
        now: Date = Date(),
        persistentErrorThreshold: Int = 3,
        persistentErrorAgeSeconds: TimeInterval = 24 * 60 * 60
    ) -> Self {
        let everOn = document.everEnabled
        let turnedOffInJournal = journal?.state == "off"
        let journalTooOld = paired && capability == .notListed

        // 1. Access revoked or narrowed after having been turned on -> needs attention.
        if everOn && !turnedOffInJournal && document.enabled {
            if access == .limited {
                return Self(
                    sourceState: .needsAttention,
                    tileSubtext: PhotosVocabulary.limitedTile,
                    showsTileSubtext: true,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: PhotosVocabulary.limitedLater,
                    primaryAction: .openSettings,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: document.paused,
                    showsOpenJournalDoor: paired && capability == .listed,
                    showsWaitingForJournalUpdate: journalTooOld
                )
            }
            if access == .restricted {
                return Self(
                    sourceState: .needsAttention,
                    tileSubtext: PhotosVocabulary.restricted,
                    showsTileSubtext: true,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: PhotosVocabulary.restricted,
                    primaryAction: .none,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: document.paused,
                    showsOpenJournalDoor: paired && capability == .listed,
                    showsWaitingForJournalUpdate: journalTooOld
                )
            }
            if access == .denied {
                return Self(
                    sourceState: .needsAttention,
                    tileSubtext: PhotosVocabulary.accessOffTile,
                    showsTileSubtext: true,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: PhotosVocabulary.accessOffLater,
                    primaryAction: .openSettings,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: document.paused,
                    showsOpenJournalDoor: paired && capability == .listed,
                    showsWaitingForJournalUpdate: journalTooOld
                )
            }
        }

        // 2. Turned off in journal -> off state, with journal door and re-entry button.
        if turnedOffInJournal {
            let canScanDirectly = paired && !journalTooOld && access == .full
            let action: PrimaryAction = (!paired || journalTooOld) ? .none : (canScanDirectly ? .scanLibrary : .turnOn)
            return Self(
                sourceState: .off,
                tileSubtext: nil,
                showsTileSubtext: false,
                tileControl: .none,
                pageSubline: nil,
                pageReason: paired ? nil : PhotosVocabulary.unpairedReason,
                primaryAction: action,
                showsAlreadyGrantedLine: canScanDirectly,
                showsPauseResume: false,
                isPaused: false,
                showsOpenJournalDoor: paired && capability == .listed,
                showsWaitingForJournalUpdate: journalTooOld
            )
        }

        // 3. Never enabled / not yet started -> ready to set up.
        if !document.enabled {
            if !paired {
                return Self(
                    sourceState: .readyToSetUp,
                    tileSubtext: nil,
                    showsTileSubtext: false,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: PhotosVocabulary.unpairedReason,
                    primaryAction: .none,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: false,
                    showsWaitingForJournalUpdate: false
                )
            }
            if journalTooOld {
                return Self(
                    sourceState: .readyToSetUp,
                    tileSubtext: nil,
                    showsTileSubtext: false,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: nil,
                    primaryAction: .none,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: false,
                    showsWaitingForJournalUpdate: true
                )
            }
            if access == .restricted {
                return Self(
                    sourceState: .readyToSetUp,
                    tileSubtext: nil,
                    showsTileSubtext: false,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: PhotosVocabulary.restricted,
                    primaryAction: .none,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: false,
                    showsWaitingForJournalUpdate: false
                )
            }
            if access == .limited {
                return Self(
                    sourceState: .readyToSetUp,
                    tileSubtext: nil,
                    showsTileSubtext: false,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: PhotosVocabulary.limitedAtPrompt,
                    primaryAction: .openSettings,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: false,
                    showsWaitingForJournalUpdate: false
                )
            }
            if access == .denied || lastPromptResult == .denied {
                return Self(
                    sourceState: .readyToSetUp,
                    tileSubtext: nil,
                    showsTileSubtext: false,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: PhotosVocabulary.declinedAtPrompt,
                    primaryAction: .openSettings,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: false,
                    showsWaitingForJournalUpdate: false
                )
            }
            if access == .full {
                return Self(
                    sourceState: .readyToSetUp,
                    tileSubtext: nil,
                    showsTileSubtext: false,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: nil,
                    primaryAction: .scanLibrary,
                    showsAlreadyGrantedLine: true,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: false,
                    showsWaitingForJournalUpdate: false
                )
            }
            return Self(
                sourceState: .readyToSetUp,
                tileSubtext: nil,
                showsTileSubtext: false,
                tileControl: .none,
                pageSubline: nil,
                pageReason: nil,
                primaryAction: .turnOn,
                showsAlreadyGrantedLine: false,
                showsPauseResume: false,
                isPaused: false,
                showsOpenJournalDoor: false,
                showsWaitingForJournalUpdate: false
            )
        }

        // 4. The journal refused the scan because it could not confirm which photos the
        // owner took. It holds selection until a clean scan, so the page says why rather
        // than showing a scan that never ends.
        if !isScanning, let journal, journal.isAlbumCheckHold {
            return Self(
                sourceState: .needsAttention,
                tileSubtext: PhotosVocabulary.albumCheckTile,
                showsTileSubtext: true,
                tileControl: .none,
                pageSubline: nil,
                pageReason: PhotosVocabulary.albumCheckReason,
                primaryAction: .none,
                showsAlreadyGrantedLine: false,
                showsPauseResume: false,
                isPaused: document.paused,
                showsOpenJournalDoor: paired && capability == .listed,
                showsWaitingForJournalUpdate: false
            )
        }

        // 5. Scanning metadata -> setting up (or honest failure if an initial scan stopped with an error).
        let paused = document.paused || journal?.state == "paused"
        let peerDeferredAndActive = document.peerDeferralUntil.map { now < $0 } == true && journal?.state == "on"
        if isScanning || (!document.scanComplete && !paused && !peerDeferredAndActive && journal?.substate != "choose") {
            if journalTooOld {
                return Self(
                    sourceState: .readyToSetUp,
                    tileSubtext: nil,
                    showsTileSubtext: false,
                    tileControl: .none,
                    pageSubline: nil,
                    pageReason: nil,
                    primaryAction: .none,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: false,
                    showsWaitingForJournalUpdate: true
                )
            }
            if !isScanning && document.discoveryError != nil {
                let persistent = Self.isPersistentDiscoveryFailure(
                    document: document,
                    now: now,
                    failureThreshold: persistentErrorThreshold,
                    ageThreshold: persistentErrorAgeSeconds
                )
                return Self(
                    sourceState: persistent ? .needsAttention : .active,
                    tileSubtext: PhotosVocabulary.scanFailedTile,
                    showsTileSubtext: true,
                    tileControl: .none,
                    pageSubline: persistent ? nil : PhotosVocabulary.scanFailedReason,
                    pageReason: persistent ? PhotosVocabulary.scanFailedReason : nil,
                    primaryAction: persistent ? .checkNow : .none,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: false,
                    showsWaitingForJournalUpdate: false
                )
            }
            let checked = max(scanChecked, journal?.scan.itemsChecked ?? document.itemsChecked)
            let total = max(scanTotal, journal?.scan.itemsTotal ?? document.itemsTotal)
            return Self(
                sourceState: .enrolling,
                tileSubtext: PhotosVocabulary.tileScanning,
                showsTileSubtext: true,
                tileControl: .none,
                pageSubline: PhotosVocabulary.scanningProgress(checked: checked, total: total, locale: locale),
                pageReason: nil,
                primaryAction: .none,
                showsAlreadyGrantedLine: false,
                showsPauseResume: false,
                isPaused: false,
                showsOpenJournalDoor: false,
                showsWaitingForJournalUpdate: false
            )
        }

        // 6. Scan finished, awaiting range choice in journal -> setting up.
        let hasNotChosenRange: Bool = {
            if let journal {
                return journal.substate == "choose" || (journal.state == "setting_up" && journal.choice.range == nil)
            }
            return document.scanComplete && document.sentCount == 0 && !document.paused
        }()
        let abortedPreChoiceScan = hasNotChosenRange
            && document.discoveryError != nil
            && (document.pendingRecoveryScan || journal?.substate == "scanning")
        let awaitingChoice = hasNotChosenRange && !abortedPreChoiceScan
        if awaitingChoice {
            return Self(
                sourceState: journalTooOld ? .readyToSetUp : .enrolling,
                tileSubtext: journalTooOld ? nil : PhotosVocabulary.tileChoose,
                showsTileSubtext: !journalTooOld,
                tileControl: .none,
                pageSubline: journalTooOld ? nil : PhotosVocabulary.scanFinished,
                pageReason: nil,
                primaryAction: journalTooOld ? .none : .chooseInJournal,
                showsAlreadyGrantedLine: false,
                showsPauseResume: false,
                isPaused: false,
                showsOpenJournalDoor: false,
                showsWaitingForJournalUpdate: journalTooOld
            )
        }

        // 7. Paused (either locally or in journal).
        if paused {
            return Self(
                sourceState: .paused,
                tileSubtext: PhotosVocabulary.tilePaused,
                showsTileSubtext: true,
                tileControl: .toggle,
                pageSubline: PhotosVocabulary.tilePaused,
                pageReason: nil,
                primaryAction: .none,
                showsAlreadyGrantedLine: false,
                showsPauseResume: true,
                isPaused: true,
                showsOpenJournalDoor: paired && capability == .listed,
                showsWaitingForJournalUpdate: journalTooOld
            )
        }

        let hasDiscoveryError = document.discoveryError != nil
        let persistentFailure = Self.isPersistentDiscoveryFailure(
            document: document,
            now: now,
            failureThreshold: persistentErrorThreshold,
            ageThreshold: persistentErrorAgeSeconds
        )

        // 8. Bringing in chosen photos -> on with progress counts (and honest discovery note if failing).
        if let journal, (journal.substate == "bringing_in" && journal.progress.chosenTotal > 0) || (journal.progress.pendingAnalysis ?? 0) > 0 {
            let tile: String
            let page: String
            if let transferred = journal.progress.transferred {
                let total = transferred + journal.progress.waitingOnPhone
                tile = AppStrings.ios_app_importtileprogress(
                    SourceIntakeFormat.grouped(transferred, locale: locale),
                    SourceIntakeFormat.grouped(total, locale: locale)
                )
                page = tile
            } else {
                let total = journal.progress.chosenTotal
                let done = min(journal.progress.arrived, total)
                tile = PhotosVocabulary.progress(done: done, total: total, onPage: false, locale: locale)
                page = PhotosVocabulary.progress(done: done, total: total, onPage: true, locale: locale)
            }
            if hasDiscoveryError {
                return Self(
                    sourceState: persistentFailure ? .needsAttention : .active,
                    tileSubtext: persistentFailure ? PhotosVocabulary.checkFailedTile : tile,
                    showsTileSubtext: true,
                    tileControl: persistentFailure ? .none : .toggle,
                    pageSubline: page,
                    pageReason: persistentFailure ? PhotosVocabulary.checkFailedReason : PhotosVocabulary.checkRetryingLine,
                    primaryAction: persistentFailure ? .checkNow : .none,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: true,
                    isPaused: false,
                    showsOpenJournalDoor: paired && capability == .listed,
                    showsWaitingForJournalUpdate: journalTooOld
                )
            }
            return Self(
                sourceState: .active,
                tileSubtext: tile,
                showsTileSubtext: true,
                tileControl: .toggle,
                pageSubline: page,
                pageReason: nil,
                primaryAction: .none,
                showsAlreadyGrantedLine: false,
                showsPauseResume: true,
                isPaused: false,
                showsOpenJournalDoor: paired && capability == .listed,
                showsWaitingForJournalUpdate: journalTooOld
            )
        }

        // 8a. Discovery failure: never show "up to date" while checking for new photos is failing.
        if hasDiscoveryError {
            if abortedPreChoiceScan {
                return Self(
                    sourceState: persistentFailure ? .needsAttention : .active,
                    tileSubtext: PhotosVocabulary.scanFailedTile,
                    showsTileSubtext: true,
                    tileControl: .none,
                    pageSubline: persistentFailure ? nil : PhotosVocabulary.scanFailedReason,
                    pageReason: persistentFailure ? PhotosVocabulary.scanFailedReason : nil,
                    primaryAction: persistentFailure ? .checkNow : .none,
                    showsAlreadyGrantedLine: false,
                    showsPauseResume: false,
                    isPaused: false,
                    showsOpenJournalDoor: paired && capability == .listed,
                    showsWaitingForJournalUpdate: journalTooOld
                )
            }
            return Self(
                sourceState: persistentFailure ? .needsAttention : .active,
                tileSubtext: persistentFailure ? PhotosVocabulary.checkFailedTile : PhotosVocabulary.checkRetryingTile,
                showsTileSubtext: true,
                tileControl: persistentFailure ? .none : .toggle,
                pageSubline: persistentFailure ? nil : PhotosVocabulary.checkRetryingLine,
                pageReason: persistentFailure ? PhotosVocabulary.checkFailedReason : nil,
                primaryAction: persistentFailure ? .checkNow : .none,
                showsAlreadyGrantedLine: false,
                showsPauseResume: true,
                isPaused: false,
                showsOpenJournalDoor: paired && capability == .listed,
                showsWaitingForJournalUpdate: journalTooOld
            )
        }

        // 9. Steady on.
        let canWiden = journal?.choice.canWiden ?? true
        return Self(
            sourceState: .active,
            tileSubtext: PhotosVocabulary.tileSteady,
            showsTileSubtext: true,
            tileControl: .toggle,
            pageSubline: PhotosVocabulary.steadyLine(canWiden: canWiden),
            pageReason: nil,
            primaryAction: .none,
            showsAlreadyGrantedLine: false,
            showsPauseResume: true,
            isPaused: false,
            showsOpenJournalDoor: paired && capability == .listed,
            showsWaitingForJournalUpdate: journalTooOld
        )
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
        state: view.sourceState,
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
    source.viewState().tileControl
}

@MainActor
func setPhotosTile(_ source: PhotosLibraryEngine, on: Bool) async {
    if on {
        await source.resume()
    } else {
        await source.pauseWithJournalSync()
    }
}
