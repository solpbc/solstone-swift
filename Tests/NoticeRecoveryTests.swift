// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Security
import UIKit
import WebKit
import XCTest
import os
@testable import solstone_swift

nonisolated final class NoticeRecoveryTests: XCTestCase {
    private let noticeID = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    private let intent = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    private let generation = "cccccccccccccccccccccccccccccccc"

    @MainActor
    func testGlowWaitsForOnlyTheLatestTapAndDropsSelectionsWithoutDeletingInvites() throws {
        let (store, _) = NoticeSelectionStore.memory()
        let routes = PendingNotificationRouteState(selectionStore: store)
        let journal = PendingJournalOpenState()
        let social = PendingSocialJoinState(store: MemoryHeldSocialJoinStore())
        let glow = PendingGlowOpenState()
        routes.coordinate(journal: journal, social: social, glow: glow, cancelLiveTap: {})
        let space = "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/3lbkxqpbsmt2c"
        let tap = NoticeIntake(fingerprint: "tap", open: .notice(id: noticeID), heldEnvelope: nil)
        let first = UUID()
        glow.markCoverPresented(first)
        XCTAssertTrue(routes.waitingForGlow)
        journal.open(path: "/app/open/a")
        XCTAssertTrue(social.enqueueJoin(spaceRef: space))
        XCTAssertNil(journal.request)
        routes.accept(tap, pairingGeneration: 1, paired: true, pairingFingerprint: "a", intent: intent)
        XCTAssertNil(social.pendingOpen)
        XCTAssertNotNil(try store.load())
        journal.openTile("tl_0a1b2c3d4e5f60718293a4b5")
        routes.noteProbe(intent: intent, list: .supported, ready: .supported)
        XCTAssertNil(routes.notice)
        XCTAssertNil(try store.load())
        XCTAssertNotNil(journal.tileID)
        routes.acceptLocalRoute(.sources)
        XCTAssertNil(journal.tileID)
        journal.open(path: "/app/open/b")
        XCTAssertNil(routes.route)
        XCTAssertTrue(routes.waitingForGlow)
        glow.clearCoverPresented(matching: first)
        XCTAssertFalse(routes.waitingForGlow)
        XCTAssertEqual(journal.consume(pairingPresented: false)?.path, "/app/open/b")
        routes.accept(tap, pairingGeneration: 1, paired: true, pairingFingerprint: "a", intent: intent)
        glow.markCoverPresented(UUID())
        routes.resolveUnlock(gate: .paired(generation: 1, fingerprint: "a"))
        XCTAssertNil(routes.notice)
        XCTAssertNil(try store.load())
        XCTAssertEqual(social.loadHeldSpaceRef(), space)
    }

    @MainActor
    func testClosingTheUnpairedJournalAbandonsTheLinkBeforeALaterPairing() {
        let journal = PendingJournalOpenState()
        let window = ShellNavModel()
        window.arrange(twoSides: true, isPaired: false)
        window.selectFromDeck(.journal)
        journal.waitForFirstPairing(.init(path: "/app/open/a"), in: window)
        journal.noteDismissal(in: ShellNavModel())
        XCTAssertNotNil(journal.awaitingFirstPairing)
        window.closeTop()
        journal.noteDismissal(in: window)
        journal.finishFirstPairing(paired: true)
        XCTAssertNil(journal.request)
    }

    @MainActor
    func testUnpairedLinkResumesOnceAndCannotCrossAReplacement() throws {
        let journal = PendingJournalOpenState()
        let window = ShellNavModel()
        journal.open(path: "/app/open/a")
        let link = try XCTUnwrap(journal.consume(pairingPresented: false))
        journal.waitForFirstPairing(link, in: window)
        journal.noteDismissal(in: window, continuingToPairing: true)
        journal.finishFirstPairing(paired: true)
        XCTAssertNil(journal.consume(pairingPresented: true))
        XCTAssertEqual(journal.consume(pairingPresented: false), link)
        journal.finishFirstPairing(paired: true)
        XCTAssertNil(journal.request)
        journal.waitForFirstPairing(link, in: window)
        journal.clear()
        journal.finishFirstPairing(paired: true)
        XCTAssertNil(journal.request)
    }

    // MARK: - Probe Classification & Absent vs Zero unread_total

    func testNoticeProbeDistinguishesOmittedUnreadFromZeroAndShortCircuitsOlder() async {
        // Omitted unread_total -> unread == nil (not 0).
        let omittedClient = FakeNoticeProbeClient([
            (Data(#"{"protocol_version":1,"generation":"\#(self.generation)","revision":3}"#.utf8), 200, false),
            (Data(#"{"protocol_version":1}"#.utf8), 200, false),
        ])
        let omitted = await NoticeProbe.classify(port: 8474, client: omittedClient)
        XCTAssertEqual(omitted.list, .supported)
        XCTAssertEqual(omitted.ready, .supported)
        XCTAssertNil(omitted.unread)

        // Explicit unread_total: 0 -> unread == 0.
        let zeroClient = FakeNoticeProbeClient([
            (Data(#"{"protocol_version":1,"generation":"\#(self.generation)","revision":3,"unread_total":0}"#.utf8), 200, false),
            (Data(#"{"protocol_version":1}"#.utf8), 200, false),
        ])
        let zero = await NoticeProbe.classify(port: 8474, client: zeroClient)
        XCTAssertEqual(zero.unread, 0)

        // Older 404 short-circuits in 1 probe and reports listStatus == 404 for legacy test mode.
        let olderClient = FakeNoticeProbeClient([(Data("not found".utf8), 404, false)])
        let older = await NoticeProbe.classify(port: 8474, client: olderClient)
        XCTAssertEqual(older.list, .unsupported)
        XCTAssertEqual(older.ready, .unsupported)
        XCTAssertEqual(older.listStatus, 404)
        XCTAssertEqual(olderClient.paths(), ["/api/notifications?limit=1"])

        // Truncated 200 list -> offline.
        let truncatedClient = FakeNoticeProbeClient([(nil, 200, true)])
        let truncated = await NoticeProbe.classify(port: 8474, client: truncatedClient)
        XCTAssertEqual(truncated.list, .offline)
    }

    // MARK: - Offline Recovery Copy & Actions

    func testOfflineRecoveryBodyUsesNeutralCopyWhenNoDestinationAndKeepsActions() {
        XCTAssertFalse(NoticeRecovery.hasDestination(.missing))
        XCTAssertFalse(NoticeRecovery.hasDestination(nil))
        XCTAssertTrue(NoticeRecovery.hasDestination(.notice(id: self.noticeID)))
        XCTAssertTrue(NoticeRecovery.hasDestination(.legacy(path: "/app/health")))
        XCTAssertTrue(NoticeRecovery.hasDestination(.historyList))

        XCTAssertEqual(
            NoticeCopy.recoveryBody(.offline, hasDestination: false),
            AppStrings.ios_home_historyoffline()
        )
        XCTAssertEqual(
            NoticeCopy.recoveryBody(.offline, hasDestination: true),
            AppStrings.ios_home_taprecoveryoffline()
        )
        XCTAssertEqual(NoticeRecovery.recoveryActions(.offline), [.retry, .connection])
    }

    // MARK: - NoticeSceneAnchor Async Reporting

    @MainActor
    func testNoticeSceneAnchorReportsAsynchronouslyAndDeduplicates() async {
        var reports: [(String, Bool, Bool)] = []
        let probe = NoticeSceneProbe()
        probe.lastSceneID = "scene-1"

        // Calling production NoticeSceneAnchor.applyUpdate (the exact updateUIView path)
        // must NOT mutate synchronously inside the current call frame.
        NoticeSceneAnchor.applyUpdate(to: probe, active: true) { id, present, isKey in
            reports.append((id, present, isKey))
        }
        XCTAssertTrue(reports.isEmpty)
        for _ in 0..<100 where reports.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first?.0, "scene-1")
        XCTAssertEqual(reports.first?.1, false)
        XCTAssertEqual(reports.first?.2, false)

        // Identical subsequent update deduplicates via production NoticeSceneAnchor.report.
        probe.lastSceneID = "scene-1"
        NoticeSceneAnchor.applyUpdate(to: probe, active: true) { id, present, isKey in
            reports.append((id, present, isKey))
        }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(reports.count, 1)

        // Attached non-key window (e.g. iPad Split View) must still fire onReport on active false -> true -> false,
        // while deduplicating identical active values.
        probe.windowStateOverride = { ("scene-2", false) }
        NoticeSceneAnchor.applyUpdate(to: probe, active: false) { id, present, isKey in
            reports.append((id, present, isKey))
        }
        for _ in 0..<100 where reports.count < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reports.count, 2)
        XCTAssertEqual(reports.last?.0, "scene-2")
        XCTAssertEqual(reports.last?.1, true)
        XCTAssertEqual(reports.last?.2, false)

        NoticeSceneAnchor.applyUpdate(to: probe, active: true) { id, present, isKey in
            reports.append((id, present, isKey))
        }
        for _ in 0..<100 where reports.count < 3 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reports.count, 3)

        // Repeated active == true on the same non-key window deduplicates.
        NoticeSceneAnchor.applyUpdate(to: probe, active: true) { id, present, isKey in
            reports.append((id, present, isKey))
        }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(reports.count, 3)

        // Returning to active == false on the same non-key window fires again so backgrounding clears active.
        NoticeSceneAnchor.applyUpdate(to: probe, active: false) { id, present, isKey in
            reports.append((id, present, isKey))
        }
        for _ in 0..<100 where reports.count < 4 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reports.count, 4)
    }

    // MARK: - NoticeSelectionStore Keychain Preservation

    func testNoticeSelectionStoreKeychainAttributesAndUpdateFailurePreservation() throws {
        let stored = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let failUpdates = OSAllocatedUnfairLock<Bool>(initialState: false)
        let deleteCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let checkedQuery = OSAllocatedUnfairLock<Bool>(initialState: false)
        let seam = PushKeyStore.SecItemSeam(
            copy: { query in
                XCTAssertEqual(query[kSecAttrService as String] as? String, "app.solstone.swift")
                XCTAssertEqual(query[kSecAttrAccount as String] as? String, "notice-selection")
                XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, "7QCG8V4M6H.app.solstone.swift")
                XCTAssertEqual(
                    query[kSecAttrAccessible as String] as? String,
                    kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
                )
                XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
                checkedQuery.withLock { $0 = true }
                if let data = stored.withLock({ $0 }) { return (errSecSuccess, data) }
                return (errSecItemNotFound, nil)
            },
            add: { query in
                let data = query[kSecValueData as String] as? Data
                stored.withLock { $0 = data }
                return errSecSuccess
            },
            delete: { _ in
                deleteCount.withLock { $0 += 1 }
                stored.withLock { $0 = nil }
                return errSecSuccess
            },
            update: { _, attrs in
                if failUpdates.withLock({ $0 }) { return errSecInteractionNotAllowed }
                guard stored.withLock({ $0 != nil }) else { return errSecItemNotFound }
                let data = attrs[kSecValueData as String] as? Data
                stored.withLock { $0 = data }
                return errSecSuccess
            }
        )
        let store = NoticeSelectionStore(seam: seam, prefix: "7QCG8V4M6H.")
        let first = StoredNoticeSelection(id: self.noticeID, intent: self.intent, pairing: "pair-a")
        try store.save(first)
        XCTAssertEqual(try store.load(), first)
        XCTAssertTrue(checkedQuery.withLock { $0 })

        // Update-in-place failure preserves prior selection without deleting it.
        failUpdates.withLock { $0 = true }
        let replacement = StoredNoticeSelection(
            id: "11111111111111111111111111111111", intent: self.intent, pairing: "pair-a"
        )
        XCTAssertThrowsError(try store.save(replacement)) { error in
            XCTAssertEqual(error as? NoticeSelectionStoreError, .interactionNotAllowed)
        }
        XCTAssertEqual(deleteCount.withLock { $0 }, 0)
        XCTAssertEqual(try store.load(), first)
    }

    // MARK: - Relaunch Nag Retirement, Dismiss Policy & Local Tap Precedence

    @MainActor
    func testDismissRecoveryRetiresNagLoopsAndDeletesPersistedSelection() throws {
        let (store, _) = NoticeSelectionStore.memory()
        let state = PendingNotificationRouteState(selectionStore: store)

        // Terminal .notYet immediately clears Keychain persistence so even force-quit never nags.
        state.accept(
            NoticeIntake(fingerprint: "fp-1", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 1,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        XCTAssertNotNil(try store.load())
        state.noteProbe(intent: self.intent, list: .unsupported, ready: .unsupported)
        XCTAssertEqual(state.notice?.shownLimitation, .notYet)
        XCTAssertNil(try store.load())

        // Terminal .denied also clears Keychain persistence immediately.
        state.accept(
            NoticeIntake(fingerprint: "fp-denied", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 1,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        XCTAssertNotNil(try store.load())
        state.noteProbe(intent: self.intent, list: .denied, ready: .supported)
        XCTAssertEqual(state.notice?.shownLimitation, .denied)
        XCTAssertNil(try store.load())

        // Dismissing .offline retires pending notice & deletes Keychain selection.
        state.accept(
            NoticeIntake(fingerprint: "fp-2", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 1,
            paired: true,
            pairingFingerprint: "pair-a",
            intent: self.intent
        )
        state.noteProbe(intent: self.intent, list: .offline, ready: .offline)
        XCTAssertEqual(state.notice?.shownLimitation, .offline)
        XCTAssertNotNil(try store.load())
        state.dismissRecovery()
        XCTAssertNil(state.notice)
        XCTAssertNil(try store.load())

        // Fresh launch after dismiss restores nil (no relaunch nag).
        let relaunched = PendingNotificationRouteState(selectionStore: store)
        relaunched.resolveUnlock(gate: .paired(generation: 1, fingerprint: "pair-a"))
        XCTAssertNil(relaunched.notice)

        // Dismissing surfaceLimitation (.unpaired) clears surfaceLimitation.
        state.accept(
            NoticeIntake(fingerprint: "fp-3", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 0,
            paired: false
        )
        XCTAssertEqual(state.surfaceLimitation, .unpaired)
        state.dismissRecovery()
        XCTAssertNil(state.surfaceLimitation)

        // Dismiss policy covers Retry/iPhone Connection, iPad Connection, scene-claim loss (background), and Back/swipe-down.
        XCTAssertEqual(
            NoticeRecoveryDismissPolicy.evaluate(hasPendingHandoff: true, preserveAndRecheck: false),
            .resumeHandoff
        )
        XCTAssertEqual(
            NoticeRecoveryDismissPolicy.evaluate(hasPendingHandoff: false, preserveAndRecheck: true),
            .preserveAndRecheck
        )
        XCTAssertEqual(
            NoticeRecoveryDismissPolicy.evaluate(hasPendingHandoff: false, preserveAndRecheck: false, programmaticSync: true),
            .preserveQuietly
        )
        XCTAssertEqual(
            NoticeRecoveryDismissPolicy.evaluate(hasPendingHandoff: false, preserveAndRecheck: false),
            .retirePending
        )
    }

    @MainActor
    func testLocalTapPrecedenceIncludingLockedKeychainTwin() throws {
        // 1) Unlocked: local route clears restored pending notice.
        let (store, _) = NoticeSelectionStore.memory()
        try store.save(StoredNoticeSelection(id: self.noticeID, intent: self.intent, pairing: "pair-a"))
        let state = PendingNotificationRouteState(selectionStore: store)
        state.resolveUnlock(gate: .paired(generation: 1, fingerprint: "pair-a"))
        XCTAssertNotNil(state.notice)
        state.acceptLocalRoute(.sources)
        XCTAssertEqual(state.route, .sources)
        XCTAssertNil(state.notice)
        XCTAssertNil(try store.load())

        // 2) Locked twin: store.delete() fails with errSecInteractionNotAllowed, route is consumed,
        //    then unlock flushes pendingSelectionClear instead of re-hydrating over Sources.
        let locked = OSAllocatedUnfairLock<Bool>(initialState: true)
        let saved = OSAllocatedUnfairLock<Data?>(
            initialState: NoticeRecovery.encodeSelection(StoredNoticeSelection(id: self.noticeID, intent: self.intent, pairing: "pair-a"))
        )
        let seam = PushKeyStore.SecItemSeam(
            copy: { _ in
                if locked.withLock({ $0 }) { return (errSecInteractionNotAllowed, nil) }
                if let data = saved.withLock({ $0 }) { return (errSecSuccess, data) }
                return (errSecItemNotFound, nil)
            },
            add: { _ in errSecSuccess },
            delete: { _ in
                if locked.withLock({ $0 }) { return errSecInteractionNotAllowed }
                saved.withLock { $0 = nil }
                return errSecSuccess
            }
        )
        let lockedStore = NoticeSelectionStore(seam: seam, prefix: "7QCG8V4M6H.")
        let lockedState = PendingNotificationRouteState(selectionStore: lockedStore)
        lockedState.acceptLocalRoute(.sources)
        lockedState.route = nil // Applied by shell before device unlock.
        locked.withLock { $0 = false }
        lockedState.resolveUnlock(gate: .paired(generation: 1, fingerprint: "pair-a"))
        XCTAssertNil(lockedState.notice)
        XCTAssertNil(try lockedStore.load())
    }

    @MainActor
    func testRepeatTapIncrementsPresentSerialAndTestModeRules() {
        let state = PendingNotificationRouteState()
        let intake = NoticeIntake(fingerprint: "same-tap", open: .notice(id: self.noticeID), heldEnvelope: nil)
        state.accept(intake, pairingGeneration: 2, paired: true, pairingFingerprint: "pair-a", intent: self.intent)
        let firstSerial = state.presentSerial
        state.accept(intake, pairingGeneration: 2, paired: true, pairingFingerprint: "pair-a", intent: "11111111111111111111111111111111")
        XCTAssertEqual(state.presentSerial, firstSerial + 1)
        XCTAssertEqual(state.notice?.intent, self.intent)

        // Legacy broadcast test offered ONLY on confirmed 404/501 older journal.
        XCTAssertEqual(
            NoticeRecovery.testMode(
                ownerEnabled: true, permissionDenied: false, paired: true, registered: true,
                historyLead: .older, listProbe: .unsupported, readyProbe: .unsupported, listStatus: 404
            ),
            .legacyBroadcast
        )
        XCTAssertEqual(
            NoticeRecovery.testMode(
                ownerEnabled: true, permissionDenied: false, paired: true, registered: true,
                historyLead: .older, listProbe: .unsupported, readyProbe: .unsupported, listStatus: 200
            ),
            .none
        )
    }

    // MARK: - Push-Based WebView Bridge & Intake-Nil Safety

    @MainActor
    func testJournalImportHostPushNoticeSelectionNullClearTerminationAndNilIntake() async throws {
        let entryURL = URL(string: "http://127.0.0.1:8474/app/notifications/\(self.noticeID)")!
        let host = try XCTUnwrap(JournalImportHost(entryURL: entryURL, intake: nil))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        host.install(in: config.userContentController)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: config)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.addSubview(webView)
        window.makeKeyAndVisible()
        let lockDir = FileManager.default.temporaryDirectory
            .appending(path: "notice-bridge-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let pref = DashboardLockPreference(directory: lockDir, capability: { (true, nil) }) { _ in true }
        await pref.setEnabled(true)
        let admission = DashboardAdmission(preference: pref)
        await admission.unlock()
        NoticeJournalSurface.attach(webView, admission: admission)
        defer { NoticeJournalSurface.detach(webView) }
        host.attach(to: webView)

        let state = PendingNotificationRouteState()
        state.reportShell(id: "scene-1", active: true, key: true)
        state.accept(
            NoticeIntake(fingerprint: "fp", open: .notice(id: self.noticeID), heldEnvelope: nil),
            pairingGeneration: 1, paired: true, pairingFingerprint: "pair-a", intent: self.intent
        )
        state.noteProbe(intent: self.intent, list: .supported, ready: .supported)

        let coordinator = JournalWebView.Coordinator(diagnosticLog: DiagnosticLog(), setState: { _ in })
        coordinator.watchNoticeSelection = true
        coordinator.onNoticeSelection = { selection in
            state.consume(selection, sceneID: "scene-1", covered: false)
        }
        host.onNoticeSelection = { [weak coordinator, weak webView] selection, visibleID in
            guard let coordinator, let webView else { return }
            coordinator.handleNoticeSelection(selection, visibleID: visibleID, in: webView)
        }

        // Load real top document at journal origin and verify intake == nil skips UIDropInteraction on WKContentView.
        webView.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: entryURL)
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(25))
            if !webView.isLoading,
               (try? await webView.evaluateJavaScript("document.readyState")) as? String == "complete"
            { break }
        }
        let docID = UUID().uuidString.lowercased()
        _ = await host.handle(packet: #"{"documentId":"\#(docID)","message":{"type":"host.ready"}}"#)
        XCTAssertTrue(webView.scrollView.subviews.contains { String(describing: type(of: $0)).contains("WKContentView") })
        let allHostDropInteractions = ([webView] + webView.scrollView.subviews)
            .flatMap(\.interactions)
            .compactMap { $0 as? UIDropInteraction }
            .filter { $0.delegate === host }
        XCTAssertTrue(allHostDropInteractions.isEmpty)

        _ = try await webView.evaluateJavaScript(
            """
            window.__solstoneVisibleNoticeId = () => '\(self.noticeID)';
            window.__solstoneNoticeSelection = { v: 1, intent: '\(self.intent)', id: '\(self.noticeID)' };
            true;
            """
        )
        for _ in 0..<100 where state.notice != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(state.notice)
        XCTAssertEqual(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active), self.noticeID)

        // Post-consume round-trip: notifications.js clears __solstoneNoticeSelection = null when
        // host.intent becomes null while __solstoneVisibleNoticeId() still reports the open notice.
        // The visible cache MUST remain populated for foreground APNs suppression.
        _ = try await webView.evaluateJavaScript("window.__solstoneNoticeSelection = null; true;")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active), self.noticeID)

        // Dashboard cover suppresses cached visible ID (restoring banner eligibility); unlocking restores it.
        admission.deviceLocked()
        XCTAssertTrue(admission.covered)
        XCTAssertNil(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active))
        await admission.unlock()
        XCTAssertFalse(admission.covered)
        XCTAssertEqual(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active), self.noticeID)

        // Assigning null from JS once __solstoneVisibleNoticeId() is also null clears NoticeJournalSurface's cache.
        _ = try await webView.evaluateJavaScript("window.__solstoneVisibleNoticeId = () => null; window.__solstoneNoticeSelection = null; true;")
        for _ in 0..<100 where NoticeJournalSurface.cachedVisibleNoticeID(appState: .active) != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active))

        // Process termination resets notice state & clears visible cache.
        coordinator.handleNoticeSelection(NoticeSelection(v: 1, intent: self.intent, id: self.noticeID), in: webView)
        XCTAssertEqual(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active), self.noticeID)
        coordinator.noteWebContentProcessTerminated(in: webView)
        XCTAssertNil(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active))

        // Navigating away clears cached visible notice ID; staying on the same path preserves it.
        var pageLeftCount = 0
        coordinator.setExpectedNoticePath("/app/notifications/\(self.noticeID)")
        coordinator.noteDocumentFinished(path: "/app/notifications/\(self.noticeID)", webView: webView)
        coordinator.onNoticePageLeft = { pageLeftCount += 1 }
        coordinator.handleNoticeSelection(NoticeSelection(v: 1, intent: self.intent, id: self.noticeID), in: webView)
        coordinator.noteObservedURL(path: "/app/notifications/\(self.noticeID)/", webView: webView)
        XCTAssertEqual(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active), self.noticeID)
        XCTAssertEqual(pageLeftCount, 0)
        coordinator.noteObservedURL(path: "/app/today", webView: webView)
        XCTAssertNil(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active))
        XCTAssertEqual(pageLeftCount, 1)

        // intake == nil refuses contract.pick and returns gone for host.status.
        let statusReply = try await host.handle(packet: """
        {"documentId":"\(docID)","message":{"type":"host.status","item":"\(UUID().uuidString)"}}
        """).get()
        XCTAssertTrue(statusReply.contains("\"gone\""), statusReply)

        let pickReply = try await host.handle(packet: """
        {"documentId":"\(docID)","message":{"type":"\(host.contract.pick)","id":"req-1"}}
        """).get()
        XCTAssertTrue(pickReply.contains(host.contract.unsupported), pickReply)

        // Subframe (iframe) and wrong-origin notice.selection posts must be actively refused with "unavailable"
        // without touching state or cache.
        var rejectedSelections = 0
        host.onNoticeSelection = { _, _ in rejectedSelections += 1 }
        NoticeJournalSurface.clearConfirmedVisibleNoticeID(for: webView)

        let iframeHTML = """
        <!doctype html><html><body><iframe srcdoc="<p>subframe</p>"></iframe></body></html>
        """
        webView.loadHTMLString(iframeHTML, baseURL: entryURL)
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(25))
            if !webView.isLoading,
               (try? await webView.evaluateJavaScript("document.readyState")) as? String == "complete",
               (try? await webView.evaluateJavaScript("document.querySelector('iframe')?.contentDocument?.readyState")) as? String == "complete"
            { break }
        }
        let iframeHandlerType = try await webView.evaluateJavaScript(
            "typeof document.querySelector('iframe').contentWindow.webkit.messageHandlers.\(JournalImportHost.handlerName).postMessage"
        ) as? String
        XCTAssertEqual(iframeHandlerType, "function")
        let iframeReply = try await webView.callAsyncJavaScript(
            """
            const frame = document.querySelector('iframe').contentWindow;
            frame.__solstoneNoticeSelection = { v: 1, intent: '\(self.intent)', id: '\(self.noticeID)' };
            try {
              await frame.webkit.messageHandlers.\(JournalImportHost.handlerName).postMessage(JSON.stringify({
                documentId: frame.crypto.randomUUID(),
                message: { type: 'notice.selection', selection: { v: 1, intent: '\(self.intent)', id: '\(self.noticeID)' } }
              }));
              return 'answered';
            } catch (error) {
              return String(error);
            }
            """,
            contentWorld: .page
        ) as? String
        XCTAssertTrue(iframeReply?.contains("unavailable") == true, String(describing: iframeReply))
        XCTAssertEqual(rejectedSelections, 0)
        XCTAssertNil(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active))

        let wrongOrigin = URL(string: "http://127.0.0.1:9999/app/notifications/\(self.noticeID)")!
        webView.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: wrongOrigin)
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(25))
            if !webView.isLoading,
               (try? await webView.evaluateJavaScript("document.readyState")) as? String == "complete"
            { break }
        }
        let wrongHandlerType = try await webView.evaluateJavaScript(
            "typeof window.webkit.messageHandlers.\(JournalImportHost.handlerName).postMessage"
        ) as? String
        XCTAssertEqual(wrongHandlerType, "function")
        let wrongOriginReply = try await webView.callAsyncJavaScript(
            """
            window.__solstoneNoticeSelection = { v: 1, intent: '\(self.intent)', id: '\(self.noticeID)' };
            try {
              await window.webkit.messageHandlers.\(JournalImportHost.handlerName).postMessage(JSON.stringify({
                documentId: crypto.randomUUID(),
                message: { type: 'notice.selection', selection: { v: 1, intent: '\(self.intent)', id: '\(self.noticeID)' } }
              }));
              return 'answered';
            } catch (error) {
              return String(error);
            }
            """,
            contentWorld: .page
        ) as? String
        XCTAssertTrue(wrongOriginReply?.contains("unavailable") == true, String(describing: wrongOriginReply))
        XCTAssertEqual(rejectedSelections, 0)
        XCTAssertNil(NoticeJournalSurface.cachedVisibleNoticeID(appState: .active))

        host.teardown(controller: config.userContentController)
    }

    // MARK: - Swift-Only Security & Custody Paths

    func testSwiftCustodyInterpretRefreshClaimingSceneAndDecide() throws {
        let noticeID = self.noticeID
        // interpret: local categories, retired chat, missing envelope, valid/locked/rejected seal.
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: NoticeRecovery.sourcesCategoryIdentifier, userInfo: [:], readSeal: { _ in .rejected }),
            .local(.sources)
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: NoticeRecovery.observerActivityRearmCategoryIdentifier, userInfo: [:], readSeal: { _ in .rejected }),
            .local(.observerActivityRearm)
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: NoticeRecovery.screencastUnconfirmedCategoryIdentifier, userInfo: [:], readSeal: { _ in .rejected }),
            .local(.screencast)
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: "SOLSTONE_SOL_CHAT_REQUEST", userInfo: ["e": "ignored"], readSeal: { _ in .rejected }),
            .local(.today)
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: "", userInfo: [:], readSeal: { _ in .rejected }),
            .local(.today)
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: "", userInfo: ["e": "env"], readSeal: { _ in .opened(.notice(id: noticeID)) }),
            .journal(open: .notice(id: noticeID), heldEnvelope: nil)
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: "", userInfo: ["e": "env"], readSeal: { _ in .keyUnavailable(envelope: "env") }),
            .journal(open: nil, heldEnvelope: "env")
        )
        XCTAssertEqual(
            NoticeRecovery.interpret(categoryId: "", userInfo: ["e": "env"], readSeal: { _ in .rejected }),
            .dropped
        )

        // classifyRefresh / reloadPairing: confirmed absence vs unavailable Keychain read.
        XCTAssertEqual(
            NoticeRecovery.reloadPairing(protected: false, snapshotPaired: false) { (1, "fp") },
            .notNeeded
        )
        XCTAssertEqual(
            NoticeRecovery.reloadPairing(protected: true, snapshotPaired: false) { nil },
            .absent
        )
        XCTAssertEqual(
            NoticeRecovery.reloadPairing(protected: true, snapshotPaired: false) { (2, "fp-2") },
            .present(generation: 2, fingerprint: "fp-2")
        )
        XCTAssertEqual(
            NoticeRecovery.classifyRefresh(protectedAvailable: true, snapshotPaired: false, generation: 0, fingerprint: nil, reload: .absent),
            .unpaired
        )
        XCTAssertEqual(
            NoticeRecovery.classifyRefresh(protectedAvailable: true, snapshotPaired: false, generation: 0, fingerprint: nil, reload: .unavailable),
            .protectedUnavailable
        )

        // claimingScene: sole key wins, sole eligible wins if none key, covered/ambiguous returns nil.
        XCTAssertEqual(
            NoticeRecovery.claimingScene([
                SceneBid(id: "s1", active: true, covered: false, key: false),
                SceneBid(id: "s2", active: true, covered: false, key: true),
            ]),
            "s2"
        )
        XCTAssertEqual(
            NoticeRecovery.claimingScene([SceneBid(id: "s1", active: true, covered: false, key: false)]),
            "s1"
        )
        XCTAssertNil(NoticeRecovery.claimingScene([
            SceneBid(id: "s1", active: true, covered: true, key: true),
        ]))
        XCTAssertNil(NoticeRecovery.claimingScene([
            SceneBid(id: "s1", active: true, covered: false, key: false),
            SceneBid(id: "s2", active: true, covered: false, key: false),
        ]))

        // decide: ready notice/missingPath, older legacy vs notYet, offline/locked/denied holds.
        XCTAssertEqual(
            NoticeRecovery.decide(open: .notice(id: self.noticeID), list: .supported, ready: .supported),
            .url("/app/notifications/\(self.noticeID)", limitation: nil)
        )
        XCTAssertEqual(
            NoticeRecovery.decide(open: .missing, list: .supported, ready: .supported),
            .url(NoticeRecovery.historyPath, limitation: .missingPath)
        )
        XCTAssertEqual(
            NoticeRecovery.decide(open: .legacy(path: "/app/health"), list: .unsupported, ready: .unsupported),
            .url("/app/health", limitation: nil)
        )
        XCTAssertEqual(
            NoticeRecovery.decide(open: .notice(id: self.noticeID), list: .unsupported, ready: .unsupported),
            .withheld(.notYet)
        )
        XCTAssertEqual(
            NoticeRecovery.decide(open: .missing, list: .unsupported, ready: .unsupported),
            .today
        )
        XCTAssertEqual(
            NoticeRecovery.decide(open: .notice(id: self.noticeID), list: .offline, ready: .supported),
            .withheld(.offline)
        )
        XCTAssertEqual(
            NoticeRecovery.decide(open: .notice(id: self.noticeID), list: .supported, ready: .locked),
            .withheld(.locked)
        )
        XCTAssertEqual(
            NoticeRecovery.decide(open: .notice(id: self.noticeID), list: .denied, ready: .supported),
            .withheld(.denied)
        )
    }
}

private nonisolated final class FakeNoticeProbeClient: NoticeProbeFetching, Sendable {
    private struct State: Sendable {
        var responses: [(Data?, Int, Bool)]
        var paths: [String] = []
    }
    private let state: OSAllocatedUnfairLock<State>
    init(_ responses: [(Data?, Int, Bool)]) {
        self.state = OSAllocatedUnfairLock(initialState: State(responses: responses))
    }
    func cappedSourceRequest(localPort: Int, path: String, timeout: Duration, maxBytes: Int) async throws -> (data: Data?, status: Int, truncated: Bool) {
        self.state.withLock { state in
            state.paths.append(path)
            return state.responses.removeFirst()
        }
    }
    func paths() -> [String] { self.state.withLock { $0.paths } }
}
