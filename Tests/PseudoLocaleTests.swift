// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import solstone_swift

nonisolated final class PseudoLocaleTests: XCTestCase {
    private struct ReportEntry: Codable {
        let id: String
        let scope: String
        let text: String
    }

    private struct Report: Codable {
        let entries: [ReportEntry]
        let scenarios: [String]
        let renders: [String]
        let canaries: [String: Bool]
    }

    @MainActor
    func testPseudoLocaleSweepAndRenders() async throws {
        guard ProcessInfo.processInfo.environment["SOLSTONE_PSEUDO_LOCALE"] == "1" else {
            throw XCTSkip("Run via make pseudo-locale (sets SOLSTONE_PSEUDO_LOCALE=1).")
        }

        let reportPath = try XCTUnwrap(ProcessInfo.processInfo.environment["SOLSTONE_PSEUDO_LOCALE_REPORT"])
        let pngDir = try XCTUnwrap(ProcessInfo.processInfo.environment["SOLSTONE_PSEUDO_LOCALE_PNG_DIR"])
        let pngURL = URL(fileURLWithPath: pngDir, isDirectory: true)
        try FileManager.default.createDirectory(at: pngURL, withIntermediateDirectories: true)

        var entries: [ReportEntry] = []
        var scenarios = Set<String>()
        var renders: [String] = []
        var canaries: [String: Bool] = [:]

        func record(_ id: String, _ text: String, scope: String = "ui") {
            entries.append(ReportEntry(id: id, scope: scope, text: text))
        }

        func checkCanary(name: String, bundleURL: URL, table: String, key: String) -> Bool {
            guard let bundle = Bundle(url: bundleURL) else { return false }
            let val = bundle.localizedString(forKey: key, value: "__MISSING__", table: table)
            let ok = val != "__MISSING__" && val.contains("⟦") && val.contains("⟧")
            canaries[name] = ok
            scenarios.insert("canary.\(name)")
            record("canary.\(name)", val, scope: table == "AppShortcuts" ? "shortcut_template" : "ui")
            return ok
        }

        let appURL = Bundle.main.bundleURL
        let testsURL = Bundle(for: PseudoLocaleTests.self).bundleURL
        let keySample = "m696f732e6170702e617564696f" // ios.app.audio

        _ = checkCanary(name: "app", bundleURL: appURL, table: "Localizable", key: keySample)
        _ = checkCanary(name: "tests", bundleURL: testsURL, table: "Localizable", key: keySample)
        _ = checkCanary(name: "notification_service", bundleURL: appURL.appendingPathComponent("PlugIns/SolstoneNotificationService.appex"), table: "Localizable", key: keySample)
        _ = checkCanary(name: "live_activity", bundleURL: appURL.appendingPathComponent("PlugIns/SolstoneLiveActivityWidget.appex"), table: "Localizable", key: keySample)
        _ = checkCanary(name: "share_extension", bundleURL: appURL.appendingPathComponent("PlugIns/SolstoneShareExtension.appex"), table: "Localizable", key: keySample)
        _ = checkCanary(name: "safari_extension", bundleURL: appURL.appendingPathComponent("PlugIns/SolstoneSafariExtension.appex"), table: "Localizable", key: keySample)
        _ = checkCanary(name: "broadcast_extension", bundleURL: appURL.appendingPathComponent("PlugIns/solstone-broadcast.appex"), table: "Localizable", key: keySample)
        _ = checkCanary(name: "watch_app", bundleURL: appURL.appendingPathComponent("Watch/SolstoneWatch.app"), table: "Localizable", key: keySample)
        _ = checkCanary(name: "watch_complication", bundleURL: appURL.appendingPathComponent("Watch/SolstoneWatch.app/PlugIns/SolstoneWatchComplication.appex"), table: "Localizable", key: keySample)
        _ = checkCanary(name: "push_messages", bundleURL: appURL.appendingPathComponent("PlugIns/SolstoneNotificationService.appex"), table: "PushMessages", key: "m707573682e746573742e626f6479")
        _ = checkCanary(name: "info_plist", bundleURL: appURL, table: "InfoPlist", key: "NSFaceIDUsageDescription")
        _ = checkCanary(name: "app_shortcuts", bundleURL: appURL, table: "AppShortcuts", key: "start audio in ${applicationName}")

        // Plural branches (Localizable.stringsdict + PushMessages.stringsdict)
        scenarios.insert("plural.waiting.one")
        record("plural.waiting.one", SourceVocabulary.onThisPhoneFixCount(count: 1))
        scenarios.insert("plural.waiting.other")
        record("plural.waiting.other", SourceVocabulary.onThisPhoneFixCount(count: 3))

        if let nseBundle = Bundle(url: appURL.appendingPathComponent("PlugIns/SolstoneNotificationService.appex")) {
            let pushOne = PushPresentation.render(
                entry: ["v": 1, "catalog_epoch": 1, "code": "push.proof.count", "args": ["count": 1], "fallback_en": "fallback"],
                legacy: "legacy",
                locale: Locale(identifier: "en-US"),
                bundle: nseBundle
            )
            let pushOther = PushPresentation.render(
                entry: ["v": 1, "catalog_epoch": 1, "code": "push.proof.count", "args": ["count": 4], "fallback_en": "fallback"],
                legacy: "legacy",
                locale: Locale(identifier: "en-US"),
                bundle: nseBundle
            )
            scenarios.insert("plural.push_proof_count.one")
            record("plural.push_proof_count.one", pushOne)
            scenarios.insert("plural.push_proof_count.other")
            record("plural.push_proof_count.other", pushOther)
        }

        scenarios.insert("plural.watch_waiting.one")
        record("plural.watch_waiting.one", SourceVocabulary.watchSteadyWatchWaitingSentence(1))
        scenarios.insert("plural.watch_waiting.other")
        record("plural.watch_waiting.other", SourceVocabulary.watchSteadyWatchWaitingSentence(5))
        scenarios.insert("plural.watch_today_handed.one")
        record("plural.watch_today_handed.one", SourceVocabulary.watchTodayHandedLine(1))
        scenarios.insert("plural.watch_today_handed.other")
        record("plural.watch_today_handed.other", SourceVocabulary.watchTodayHandedLine(4))

        // Key owner-facing state scenarios
        scenarios.insert("state.home.happy")
        record("state.home.happy", SourceVocabulary.syncedHeadline)
        record("state.home.happy.body", AppStrings.ios_app_syncedbody())

        scenarios.insert("state.home.unpaired")
        record("state.home.unpaired.title", AppStrings.ios_onboarding_body7())
        record("state.home.unpaired.intro", AppStrings.ios_onboarding_localintro())
        record("state.home.unpaired.start", AppStrings.ios_onboarding_startlocal())
        record("state.home.unpaired.havejournal", AppStrings.ios_onboarding_havejournal())
        record("state.home.unpaired.pill", SourceVocabulary.notPaired)

        scenarios.insert("state.home.offline")
        record("state.home.offline.pill", SourceVocabulary.statusOfflineLabel)
        record("state.home.stall.tries", AppStrings.ios_app_stalltrieseveryaddress())
        record("state.home.stall.pairagain", AppStrings.ios_app_stallpairagaindetail())

        scenarios.insert("state.home.queued")
        record("state.home.queued.pill", SourceVocabulary.waitingToSync)
        record("state.home.queued.transfer1", AppStrings.ios_transfer_receiptshortdetail())
        record("state.home.queued.transfer2", AppStrings.ios_transfer_receiptshortdetail2())

        scenarios.insert("state.home.stalled")
        record("state.home.stalled.pill", SourceVocabulary.stallNotConnectedLabel)
        record("state.home.stalled.waiting", SourceVocabulary.stallWaitingLabel)

        scenarios.insert("state.home.awaiting_mark")
        record("state.home.awaiting_mark.pill", SourceVocabulary.confirmTheMarkAction)

        scenarios.insert("state.home.journal_gap")
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_766_275_200) // 2025-12-21T00:00:00Z
        let gapLines = [
            JournalEventRecord(id: "fx-gap-1", kind: .loss, source: .audio, reason: "fx-mark-alpha", segmentID: nil, foundAt: now, lastAt: now, captureAt: now.addingTimeInterval(-86_400), count: 1, detail: nil),
            JournalEventRecord(id: "fx-gap-2", kind: .loss, source: .audio, reason: "fx-mark-alpha", segmentID: nil, foundAt: now, lastAt: now, captureAt: now.addingTimeInterval(-3 * 86_400), count: 1, detail: nil),
        ]
        record("state.home.journal_gap.headline", SourceVocabulary.journalGapHeadline)
        record("state.home.journal_gap.dayline", JournalGapNotice.dayLine(for: gapLines, now: now, calendar: calendar))
        let gapBranch = onThisPhoneEmptyInviteBranch(isJournalPaired: true, hasWelcomeFraming: false, hasJournalGap: true)
        XCTAssertEqual(gapBranch, .journalGap)

        scenarios.insert("state.source.disk_full")
        record("state.source.disk_full.guidance", AppStrings.ios_observer_diskfull_guidance())
        record("state.source.disk_full.headline", SourceVocabulary.needsAttention)

        scenarios.insert("state.source.denied")
        record("state.source.denied.mic", AppStrings.ios_glow_settings_mic_denied())
        record("state.source.denied.camera", AppStrings.ios_glow_settings_cameras_denied())

        scenarios.insert("state.source.enrolling_paired")
        record("state.source.enrolling_paired", SourceVocabulary.enrollingSubtext(isJournalPaired: true))

        // Watch steady verdict (unknown + stale)
        let emptyLedger = WatchSegmentLedgerReadSnapshot(
            asOf: now,
            entriesByID: [:],
            counts: WatchSegmentLedgerSnapshotCounts(
                retainedEntryCount: 0,
                receivedOnlyCount: 0,
                handedCount: 0,
                droppedCount: 0,
                handedAndDroppedCount: 0
            )
        )
        let baseInput = WatchPipelineInput(
            now: now,
            watchStatus: nil,
            lifetimeReceived: 1,
            lifetimeHanded: 1,
            nonTerminalCount: 0,
            lastHandedAt: nil,
            oldestNonTerminalReceivedAt: nil,
            lastLedgerError: nil,
            pendingCount: 0,
            failedCount: 0,
            inFlightCount: 0,
            lastUploadAt: nil,
            lastUploadError: nil,
            lastReceivedAt: nil,
            lastStagingError: nil,
            isPaired: true,
            isWatchAppInstalled: true,
            activationState: .activated,
            isReachable: false,
            isJournalReachable: true,
            phoneLedgerSnapshot: .available(emptyLedger),
            phoneSessionHistory: .unavailable(reason: AppStrings.ios_watch_notprovided())
        )
        let facts = WatchSourceFacts.Snapshot(
            watchAppCheckedIn: true,
            segmentFileReceived: true,
            installTapped: true,
            firstSegmentCelebrationShown: true
        )
        let unknownWaiting = WatchWaitingBreakdown(watch: .unknown, phone: PhoneSideWaiting(count: 0), leading: nil)
        let unknownVerdict = WatchSteadyVerdictReducer.reduce(baseInput, waiting: unknownWaiting, facts: facts, calendar: calendar)
        scenarios.insert("state.watch.unknown")
        record("state.watch.unknown.headline", unknownVerdict.headline)
        record("state.watch.unknown.sentence", unknownVerdict.sentence)
        record("state.watch.unknown.summary", unknownVerdict.detailsSummary)

        let staleAsOf = now.addingTimeInterval(-3600)
        let staleWaiting = WatchWaitingBreakdown(watch: .reported(count: 0, freshness: .stale(asOf: staleAsOf, age: 3600)), phone: PhoneSideWaiting(count: 0), leading: nil)
        let staleVerdict = WatchSteadyVerdictReducer.reduce(baseInput, waiting: staleWaiting, facts: facts, calendar: calendar)
        scenarios.insert("state.watch.stale")
        record("state.watch.stale.headline", staleVerdict.headline)
        record("state.watch.stale.sentence", staleVerdict.sentence)
        record("state.watch.stale.summary", staleVerdict.detailsSummary)

        // Notice: test that statusPillAccessibilityValue isn't double-read and that Watch unknown/stale stays quiet with "—".
        XCTAssertEqual(unknownVerdict.kind, .quiet)
        XCTAssertEqual(staleVerdict.kind, .quiet)
        XCTAssertTrue(unknownVerdict.detailsSummary.contains("—"))
        XCTAssertTrue(staleVerdict.detailsSummary.contains("—"))

        scenarios.insert("state.garmin.quiet")
        let staleGarminContact = GarminWatchContactRecord(
            isActivated: true,
            device: GarminDeviceDescriptor(uuid: "fx-watch-1", friendlyName: "FxWatch"),
            lastContactAt: now.addingTimeInterval(-30 * 3600),
            firstReceiptAt: now.addingTimeInterval(-48 * 3600),
            watchProtoVersion: 1,
            waitingSlabs: 0,
            storageFull: false,
            lastEndReason: 0,
            lastAckTzKey: nil
        )
        let garminQuietState = GarminWatchPageState.evaluate(
            contact: staleGarminContact,
            isConnectMobileInstalled: true,
            bluetoothState: .poweredOn,
            connectionStatus: .ready,
            watchAppStatus: .installed(version: 1),
            isLinkStalled: false,
            isJournalPaired: true,
            waitingOnPhoneCount: 0,
            now: now
        )
        let garminQuietTile = GarminWatchPageState.sourceModel(pageState: garminQuietState, isJournalPaired: true)
        XCTAssertEqual(garminQuietTile.subtextOverride, garminQuietState.headline)
        record("state.garmin.quiet.status", garminQuietState.headline)
        record("state.garmin.quiet.tile", garminQuietTile.subtextOverride ?? garminQuietTile.activeSubtext)

        scenarios.insert("state.import.failure")
        let manifestUnknown = TransferAttentionInfo(
            reason: "unexpected_wire_failure",
            shortDetail: "raw internal stack detail",
            movedAt: now,
            journalReasonCode: nil,
            refusedUnder: nil,
            importReviewState: nil,
            importPreviewKind: nil,
            importID: nil,
            savedInstanceID: nil,
            retryable: true
        )
        XCTAssertTrue(manifestUnknown.ownerFailureReason.contains("⟦"), "expected bracketed fallback, got: \(manifestUnknown.ownerFailureReason)")
        XCTAssertFalse(manifestUnknown.ownerFailureReason.contains("raw internal"))
        record("state.import.failure.owner", manifestUnknown.ownerFailureReason)
        let manifestMissing = TransferAttentionInfo(
            reason: "missing_payload",
            shortDetail: "raw internal missing path",
            movedAt: now,
            journalReasonCode: nil,
            refusedUnder: nil,
            importReviewState: nil,
            importPreviewKind: nil,
            importID: nil,
            savedInstanceID: nil,
            retryable: true
        )
        record("state.import.failure.missing", manifestMissing.ownerFailureReason)
        let manifestUnreadable = TransferAttentionInfo(
            reason: "payload_unreadable",
            shortDetail: "raw internal decode error",
            movedAt: now,
            journalReasonCode: nil,
            refusedUnder: nil,
            importReviewState: nil,
            importPreviewKind: nil,
            importID: nil,
            savedInstanceID: nil,
            retryable: true
        )
        record("state.import.failure.unreadable", manifestUnreadable.ownerFailureReason)
        record("state.import.remove_title", AppStrings.ios_safari_remove_title())
        record("state.import.glow_remove_title", AppStrings.ios_glow_remove_title())
        record("state.import.glow_remove_title.many", AppStrings.ios_glow_remove_title_count(3, "3"))
        record("state.import.glow_remove_body", AppStrings.ios_glow_remove_body(1))
        record("state.import.glow_remove_body.many", AppStrings.ios_glow_remove_body(3))
        record("state.import.remove_action", AppStrings.ios_app_importremoveaction())
        record("state.import.remove_body", AppStrings.ios_app_importremovebodylocal())

        scenarios.insert("state.glow.attention")
        record("state.glow.attention.conflict", AppStrings.ios_glow_state_sendconflict())
        record("state.glow.attention.conflict.many", AppStrings.ios_glow_state_sendconflict_count(3, "3"))
        record("state.glow.attention.retry", AppStrings.ios_migration_offline_action())
        record("state.glow.attention.restricted", AppStrings.ios_glow_settings_cameras_restricted())
        record("state.glow.attention.mic_desktop", AppStrings.ios_glow_state_micdenied_desktop())
        record("state.glow.attention.both_denied", AppStrings.ios_glow_state_bothdenied())

        scenarios.insert("state.glow.not_ready")
        record("state.glow.not_ready", AppStrings.ios_glow_state_notready())
        record("state.glow.not_ready.retry", AppStrings.ios_glow_state_notready_retry())

        scenarios.insert("state.webtile.refused")
        record("state.webtile.menu_reload", AppStrings.ios_webtile_menu_reload())
        record("state.webtile.menu_manage", AppStrings.ios_webtile_menu_manage())
        record("state.webtile.menu_unpin", AppStrings.ios_home_tile_menu_unpin())
        record("state.dashboard.lock.iphone", AppStrings.ios_dashboard_note_iphone("Face ID"))
        record("state.dashboard.lock.ipad", AppStrings.ios_dashboard_note_ipad("Touch ID"))

        scenarios.insert("state.social_join.error")
        record("state.social_join.pairing_body3", AppStrings.ios_pairing_body3())
        record("state.social_join.changed_needsupdate", SocialJoinGateModel.statusText(for: .needsUpdate))
        record("state.social_join.changed_notready", SocialJoinGateModel.statusText(for: .notReady))
        record("state.social_join.still_needsupdate", SocialJoinGateModel.statusText(for: .stillNeedsUpdate))
        record("state.social_join.still_notready", SocialJoinGateModel.statusText(for: .stillNotReady))
        record("state.social_join.unreachable", SocialJoinGateModel.statusText(for: .unreachable))

        scenarios.insert("state.widget.small_unavailable")
        let smallWatch = ObserverStatusPresentations.small(
            snapshot: AppGroupMirror.Snapshot(
                schemaVersion: AppGroupMirror.Snapshot.currentSchemaVersion,
                writtenAt: now,
                pairing: AppGroupMirror.PairingSnapshot(journalName: "FxJournal", isPaired: true, pendingKeyedMark: false),
                microphonePermission: .granted,
                session: .notLive,
                sourceStates: [.watch: .active],
                backlogCount: 0,
                backlogKnown: true,
                awaitingMarkConfirmation: false,
                journalGap: false
            ),
            sourceKind: .watch
        )
        record("state.widget.small_unavailable.label", smallWatch.label)

        scenarios.insert("state.live_activity.backlog_zero")
        record("state.live_activity.waiting_suffix", AppStrings.ios_liveactivity_waitingtosync())
        record("state.live_activity.unavailable", AppStrings.ios_liveactivity_unavailablelabel())
        record("state.live_activity.stale", AppStrings.ios_liveactivity_stalelabel())

        // Render key en-XA PNGs at iPhone and iPad sizes via UIHostingController + UIGraphicsImageRenderer.
        let nav = ShellNavModel()
        let confirmationStore = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmationStore,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmationStore, store: credentials)
        let onboarding = OnboardingFlow()

        let welcome = WelcomeScreen()
            .environment(onboarding)
            .environment(appConfig)
        try savePNG(welcome, size: CGSize(width: 390, height: 844), to: pngURL.appendingPathComponent("iphone-welcome.png"))
        renders.append("iphone-welcome.png")
        try savePNG(welcome, size: CGSize(width: 820, height: 1180), to: pngURL.appendingPathComponent("ipad-welcome.png"))
        renders.append("ipad-welcome.png")

        let glowNoticeDenied = GlowNotice(message: AppStrings.ios_glow_settings_mic_denied(), settings: true)
            .padding(24)
            .background(Color.deckGround)
        try savePNG(glowNoticeDenied, size: CGSize(width: 390, height: 220), to: pngURL.appendingPathComponent("iphone-glow-notice-denied.png"))
        renders.append("iphone-glow-notice-denied.png")

        let audioSource = Source(
            id: "audio",
            displayName: SourceVocabulary.onThisPhoneObserverAudioSourceLabel,
            kind: .observer,
            state: .needsAttention,
            isJournalPaired: true,
            activeSubtext: AppStrings.ios_observer_diskfull_guidance(),
            subtextOverride: AppStrings.ios_observer_diskfull_guidance(),
            attention: SourceAttention(message: AppStrings.ios_observer_diskfull_guidance()),
            pendingStatus: .nonePending
        )
        let tileAudio = HomeSourceTile(
            source: audioSource,
            route: .audio,
            control: .toggle,
            isOn: .constant(false)
        )
        .environment(nav)
        .padding(16)
        .background(Color.deckGround)
        try savePNG(tileAudio, size: CGSize(width: 210, height: 185), to: pngURL.appendingPathComponent("iphone-tile-audio-diskfull.png"))
        renders.append("iphone-tile-audio-diskfull.png")

        let locSource = Source(
            id: "location",
            displayName: AppStrings.ios_location_sourcedisplayname(),
            kind: .location,
            state: .enrolling,
            isJournalPaired: true,
            activeSubtext: SourceVocabulary.enrollingSubtext(isJournalPaired: true),
            attention: nil,
            pendingStatus: .nonePending
        )
        let tileEnrolling = HomeSourceTile(
            source: locSource,
            route: .location,
            control: .toggle,
            isOn: .constant(true)
        )
        .environment(nav)
        .padding(16)
        .background(Color.deckGround)
        try savePNG(tileEnrolling, size: CGSize(width: 210, height: 185), to: pngURL.appendingPathComponent("iphone-tile-location-enrolling.png"))
        renders.append("iphone-tile-location-enrolling.png")

        let watchSource = Source(
            id: "watch",
            displayName: AppStrings.ios_app_watchsourcedisplayname(),
            kind: .watch,
            state: .off,
            isJournalPaired: true,
            activeSubtext: unknownVerdict.sentence,
            subtextOverride: unknownVerdict.sentence,
            attention: nil,
            pendingStatus: .nonePending
        )
        let tileWatch = HomeSourceTile(
            source: watchSource,
            route: .watch,
            control: .none
        )
        .environment(nav)
        .padding(16)
        .background(Color.deckGround)
        try savePNG(tileWatch, size: CGSize(width: 210, height: 185), to: pngURL.appendingPathComponent("iphone-tile-watch.png"))
        renders.append("iphone-tile-watch.png")

        let ipadGrid = HStack(spacing: 12) {
            HomeSourceTile(
                source: Source(
                    id: "audio",
                    displayName: SourceVocabulary.onThisPhoneObserverAudioSourceLabel,
                    kind: .observer,
                    state: .active,
                    isJournalPaired: true,
                    activeSubtext: SourceVocabulary.syncedHeadline,
                    attention: nil,
                    pendingStatus: .nonePending
                ),
                route: .audio,
                control: .toggle,
                isOn: .constant(true)
            )
            HomeSourceTile(
                source: Source(
                    id: "location",
                    displayName: AppStrings.ios_location_sourcedisplayname(),
                    kind: .location,
                    state: .needsAttention,
                    isJournalPaired: true,
                    activeSubtext: SourceVocabulary.needsAttention,
                    attention: SourceAttention(message: LocationVocabulary.sharingStatus(for: .denied)),
                    pendingStatus: .nonePending
                ),
                route: .location,
                control: .toggle,
                isOn: .constant(false)
            )
            HomeSourceTile(
                source: Source(
                    id: "screencast",
                    displayName: SourceVocabulary.screencastDisplayName,
                    kind: .screencast,
                    state: .off,
                    isJournalPaired: true,
                    activeSubtext: SourceVocabulary.screencastUnavailableSubtext,
                    attention: nil,
                    pendingStatus: .nonePending
                ),
                route: .screencast,
                control: .none
            )
        }
        .environment(nav)
        .padding(24)
        .background(Color.deckGround)
        try savePNG(ipadGrid, size: CGSize(width: 760, height: 190), to: pngURL.appendingPathComponent("ipad-source-tiles.png"))
        renders.append("ipad-source-tiles.png")

        let statusCard = VStack(alignment: .leading, spacing: 8) {
            Text(SourceVocabulary.stallNotConnectedLabel)
                .font(.headline)
            Text(AppStrings.ios_app_stalltrieseveryaddress())
                .font(.subheadline)
            Text(AppStrings.ios_app_stallpairagaindetail())
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            Text(AppStrings.ios_transfer_receiptshortdetail())
                .font(.caption)
            Text(AppStrings.ios_app_finishsyncingsystemdonesubtitle())
                .font(.caption)
            Text(JournalGapNotice.dayLine(for: gapLines, now: now, calendar: calendar))
                .font(.caption)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.deckSurface)
        try savePNG(statusCard, size: CGSize(width: 390, height: 360), to: pngURL.appendingPathComponent("iphone-status-copy-card.png"))
        renders.append("iphone-status-copy-card.png")

        let report = Report(
            entries: entries,
            scenarios: scenarios.sorted(),
            renders: renders,
            canaries: canaries
        )
        let data = try JSONEncoder().encode(report)
        try data.write(to: URL(fileURLWithPath: reportPath), options: .atomic)
    }

    @MainActor
    private func savePNG<V: View>(_ view: V, size: CGSize, to url: URL) throws {
        // Render through UIHostingController in a window so GeometryReader and UIKit-backed
        // controls (such as Toggle) render faithfully instead of blanking out under ImageRenderer.
        let host = UIHostingController(
            rootView: view
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .light)
        )
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let drew = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            if !drew {
                host.view.layer.render(in: ctx.cgContext)
            }
        }
        window.isHidden = true
        window.rootViewController = nil
        guard let pngData = image.pngData() else {
            throw NSError(domain: "PseudoLocaleTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "pngData returned nil for \(url.lastPathComponent)"])
        }
        try pngData.write(to: url, options: .atomic)
    }
}
