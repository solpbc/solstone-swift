// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class StatusPaneTests: XCTestCase {
    func testSafariAndImportHaveTheirOwnRoutesAndJoinTheTotal() {
        let p = WaitingSnapshot(mobileAggregateCount: 1, audioCount: 1,
            locationCount: 1, screencastCount: 1, watchCount: 0, safariCount: 2, importCount: 3)
        XCTAssertEqual(p.total, 6)
        XCTAssertEqual(p.rows.suffix(2).map(\.destination), [.source(.safari), .import])
    }

    func testScreenOnlyWaitingPresentationUsesScreenRouteAndAggregateTotal() {
        let presentation = WaitingSnapshot(
            mobileAggregateCount: 1,
            audioCount: 0,
            locationCount: 0,
            screencastCount: 1,
            watchCount: 0
        )

        XCTAssertEqual(presentation.total, 1)
        XCTAssertEqual(presentation.rows, [WaitingRow(source: .screencast, count: 1)])
        XCTAssertEqual(presentation.rows.first?.route, .screencast)
        XCTAssertEqual(presentation.rows.first?.kind, .screencast)
    }

    func testMixedBundleRendersThreeFacetsWithoutTripleCountingHeadline() {
        let presentation = WaitingSnapshot(
            mobileAggregateCount: 1,
            audioCount: 1,
            locationCount: 1,
            screencastCount: 1,
            watchCount: 0
        )

        XCTAssertEqual(presentation.total, 1)
        XCTAssertEqual(presentation.rows.map(\.source), [.audio, .location, .screencast])
        XCTAssertEqual(presentation.rows.map(\.route), [.audio, .location, .screencast])
        XCTAssertEqual(presentation.rows.map(\.kind), [.observer, .location, .screencast])
        XCTAssertEqual(presentation.rows.map(\.count), [1, 1, 1])
    }

    func testAddressesTriedListsEachAddressWithoutAMoreLineWhenNothingOmitted() {
        let tried = TriedAddresses(
            entries: [
                TriedAddresses.Entry(address: "192.168.1.20:7657", outcome: .couldNotProveJournal),
                TriedAddresses.Entry(address: "192.168.1.21:7657", outcome: .noAnswer),
            ],
            omittedCount: 0
        )

        XCTAssertEqual(tried.ownerLines, [
            "192.168.1.20:7657 · answered, but couldn't prove it's your journal",
            "192.168.1.21:7657 · no answer",
        ])
        XCTAssertFalse(tried.ownerLines.contains { $0.hasSuffix(" more") })
    }

    func testAddressesTriedEndsWithAndNMoreWhenOutcomesWereOmitted() {
        let entry = TriedAddresses.Entry(address: "journal-1.example:7657", outcome: .noAnswer)

        XCTAssertEqual(
            TriedAddresses(entries: [entry], omittedCount: 2).ownerLines,
            ["journal-1.example:7657 · no answer", "and 2 more"]
        )
        XCTAssertEqual(
            TriedAddresses(entries: [entry], omittedCount: 1).ownerLines.last,
            "and 1 more"
        )
    }

    func testAddressesTriedRowRendersTheOwnerLines() throws {
        let text = try StringCatalogTestSource.read(
            StringLiteralGrepSupport.worktreeRoot()
                .appendingPathComponent("Sources/Home/StatusPane.swift")
        )
        let row = try Self.slice(
            in: text,
            from: "Text(\"addresses tried\")",
            to: "shell.pane.status.addressesTried"
        )

        XCTAssertTrue(row.contains("tried.ownerLines"))
    }

    func testConnectionDetailsRequireAnActiveTunnelDespitePairedStaleContext() throws {
        let text = try StringCatalogTestSource.read(
            StringLiteralGrepSupport.worktreeRoot()
                .appendingPathComponent("Sources/Home/StatusPane.swift")
        )
        let gate = try Self.slice(
            in: text,
            from: "private var showsConnectionDetails: Bool {",
            to: "\n    private var probeDisplay"
        )
        let pane = try Self.slice(
            in: text,
            from: "private var yourJournalSection: some View {",
            to: "\n        } header: {\n            Text(self.justCopiedSnapshot"
        )

        XCTAssertTrue(gate.contains("self.appConfig.isPaired && self.tunnelManager.state.isConnected"))
        XCTAssertTrue(pane.contains("if self.showsConnectionDetails, case .connected(_, let via) = self.tunnelManager.state {"))
        XCTAssertTrue(pane.contains("LabeledContent(\n                        \"method\","))
        XCTAssertTrue(pane.contains("LabeledContent(\"uptime\")"))
        XCTAssertTrue(pane.contains("shell.pane.status.transferRate"))
    }

    func testStallTryAgainResolution() {
        XCTAssertEqual(StatusPaneStallTryAgain.resolve(.connecting), .trying)
        XCTAssertEqual(StatusPaneStallTryAgain.resolve(.connected(localPort: 1, via: .lan)), .trying)
        XCTAssertEqual(StatusPaneStallTryAgain.resolve(.disconnected), .ready)
        XCTAssertEqual(StatusPaneStallTryAgain.resolve(.error(.unreachable)), .ready)
        XCTAssertEqual(StatusPaneStallTryAgain.resolve(.error(.muxTeardown)), .ready)
        XCTAssertEqual(StatusPaneStallTryAgain.resolve(.error(.revoked)), .hidden)
    }

    func testStallTryAgainPerform() {
        var readyCount = 0
        StatusPaneStallTryAgain.ready.perform { readyCount += 1 }
        XCTAssertEqual(readyCount, 1)

        var tryingCount = 0
        StatusPaneStallTryAgain.trying.perform { tryingCount += 1 }
        XCTAssertEqual(tryingCount, 0)

        var hiddenCount = 0
        StatusPaneStallTryAgain.hidden.perform { hiddenCount += 1 }
        XCTAssertEqual(hiddenCount, 0)
    }

    func testStallJournalRowsCompositionAndOrder() {
        let states: [TunnelState] = [
            .connecting,
            .connected(localPort: 1, via: .lan),
            .error(.unreachable),
            .disconnected,
            .error(.revoked),
        ]

        for state in states {
            for displayable in [false, true] {
                for hasAddresses in [false, true] {
                    let tryAgain = StatusPaneStallTryAgain.resolve(state)
                    let rows = StatusPaneStallJournal.rows(
                        tryAgain: tryAgain,
                        hasDisplayableLastHeard: displayable,
                        hasTriedAddresses: hasAddresses
                    )

                    var expected: [StatusPaneStallJournalRow] = []
                    if displayable {
                        expected.append(.reason)
                    }
                    if case .hidden = tryAgain {} else {
                        expected.append(.tryAgain(tryAgain))
                    }
                    expected.append(.pairAgain)
                    if hasAddresses {
                        expected.append(.addresses)
                    }

                    XCTAssertEqual(rows, expected)

                    let first = try? XCTUnwrap(rows.first)
                    if displayable {
                        XCTAssertEqual(first, .reason)
                    } else if case .hidden = tryAgain {
                        XCTAssertEqual(first, .pairAgain)
                    } else {
                        XCTAssertEqual(first, .tryAgain(tryAgain))
                    }
                }
            }
        }
    }

    func testStatusPaneLeadResolveAwaitingMarkConfirmation() {
        // N = 0
        let lead0 = StatusPaneLead.resolve(
            pillState: .awaitingMarkConfirmation,
            waitingTotal: 0,
            showsConnectionDetails: false
        )
        XCTAssertEqual(lead0.region.accessibilityIdentifier, "shell.pane.status.awaitingMarkConfirmation")
        switch lead0.lead {
        case .headline(let headline):
            XCTAssertEqual(headline, SourceVocabulary.awaitingMarkConfirmationLine)
            XCTAssertNotEqual(headline, SourceVocabulary.syncedHeadline)
        case .count:
            XCTFail("expected headline lead for N = 0")
        }
        XCTAssertEqual(lead0.subline, SourceVocabulary.awaitingMarkConfirmationSubline)
        XCTAssertEqual(lead0.buttonTitle, SourceVocabulary.confirmTheMarkAction)
        if case .confirmMark(let title, let identifier) = lead0.region {
            XCTAssertEqual(title, SourceVocabulary.confirmTheMarkAction)
            XCTAssertEqual(identifier, "shell.pane.status.awaitingMarkConfirmation")
        } else {
            XCTFail("expected confirmMark region")
        }
        XCTAssertFalse(lead0.showsStandingSyncFootnote)

        // N > 0
        let lead3 = StatusPaneLead.resolve(
            pillState: .awaitingMarkConfirmation,
            waitingTotal: 3,
            showsConnectionDetails: true
        )
        XCTAssertEqual(lead3.region.accessibilityIdentifier, "shell.pane.status.awaitingMarkConfirmation")
        switch lead3.lead {
        case .count(let count, let caption, let statusLine):
            XCTAssertEqual(count, 3)
            XCTAssertEqual(caption, SourceVocabulary.waitingToSync)
            XCTAssertEqual(statusLine, SourceVocabulary.awaitingMarkConfirmationLine)
        case .headline:
            XCTFail("expected count lead for N > 0")
        }
        XCTAssertEqual(lead3.subline, SourceVocabulary.awaitingMarkConfirmationSubline)
        XCTAssertEqual(lead3.buttonTitle, SourceVocabulary.confirmTheMarkAction)
        if case .confirmMark(let title, let identifier) = lead3.region {
            XCTAssertEqual(title, SourceVocabulary.confirmTheMarkAction)
            XCTAssertEqual(identifier, "shell.pane.status.awaitingMarkConfirmation")
        } else {
            XCTFail("expected confirmMark region")
        }
        XCTAssertFalse(lead3.showsStandingSyncFootnote)
    }

    func testStatusPaneLeadForARefusedPairingOffersOnlyPairAgain() {
        for waiting in [0, 3] {
            let lead = StatusPaneLead.resolve(
                pillState: .refused,
                waitingTotal: waiting,
                showsConnectionDetails: true
            )
            XCTAssertEqual(
                lead.lead,
                waiting == 0
                    ? .headline(SourceVocabulary.rePairLine)
                    : .count(count: 3, caption: SourceVocabulary.waitingToSync, statusLine: SourceVocabulary.rePairLine)
            )
            XCTAssertEqual(lead.subline, SourceVocabulary.rePairSubline)
            XCTAssertEqual(lead.region, .pairAgain)
            XCTAssertFalse(lead.showsStandingSyncFootnote)
        }
    }

    func testOnlyAnOwnerActionMovesYourJournalUnderTheLead() {
        let states: [HomeStatusPillState] = [
            .caughtUp, .syncing, .waiting, .connecting, .offline, .stalled,
            .refused, .awaitingMarkConfirmation,
        ]
        for state in states {
            let lead = StatusPaneLead.resolve(pillState: state, waitingTotal: 2, showsConnectionDetails: true)
            XCTAssertEqual(lead.region.isOwnerAction, [.refused, .awaitingMarkConfirmation].contains(state), "\(state)")
        }
    }

    func testStatusPaneLeadResolveNonAwaitingStates() {
        let statuses: [ConnectionSyncStatus] = [
            .offline,
            .connecting,
            .reconnecting,
            .unreachable,
            .connectedIdle,
            .connectedWaiting,
            .connectedTransferring,
        ]
        for isPaired in [false, true] {
            for status in statuses {
                for showsConnectionDetails in [false, true] {
                    let pill = HomeStatusPillState.resolve(
                        isPaired: isPaired,
                        status: status,
                        hasBacklog: false,
                        isStalled: false,
                        awaitingMarkConfirmation: false
                    )
                    let lead = StatusPaneLead.resolve(
                        pillState: pill,
                        waitingTotal: 0,
                        showsConnectionDetails: showsConnectionDetails,
                        quiet: .caughtUp
                    )
                    XCTAssertNotEqual(lead.region.accessibilityIdentifier, "shell.pane.status.awaitingMarkConfirmation")
                    XCTAssertNil(lead.subline)
                    XCTAssertNil(lead.buttonTitle)
                    if showsConnectionDetails && pill != .stalled {
                        XCTAssertTrue(lead.showsStandingSyncFootnote)
                    } else {
                        XCTAssertFalse(lead.showsStandingSyncFootnote)
                    }
                }
            }
        }

        // Stalled pill
        let stalledPill = HomeStatusPillState.resolve(
            isPaired: true,
            status: .connectedIdle,
            hasBacklog: true,
            isStalled: true,
            awaitingMarkConfirmation: false
        )
        let stalledLead = StatusPaneLead.resolve(
            pillState: stalledPill,
            waitingTotal: 2,
            showsConnectionDetails: true
        )
        XCTAssertEqual(stalledLead.region.accessibilityIdentifier, "shell.pane.status.degraded")
        XCTAssertFalse(stalledLead.showsStandingSyncFootnote)
    }

    func testStatusSaysCaughtUpOnlyForAJournalThatTookSomethingInWithNothingKeptBack() {
        for (waiting, headline, subline) in [
            (WaitingSnapshot(journalHasTakenIn: true), SourceVocabulary.syncedHeadline, nil),
            (WaitingSnapshot(), SourceVocabulary.connectedLabel, SourceVocabulary.nothingWaitingToSync),
            // Something is kept back, so "nothing waiting" would be untrue too.
            (WaitingSnapshot(hiddenFolders: 1, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(foldersHoldMore: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(hasRefusedItem: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, SourceVocabulary.nothingWaitingToSync),
            (WaitingSnapshot(photosHoldMore: true, hasRefusedItem: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(failed: 1, journalHasTakenIn: true), SourceVocabulary.connectedLabel, SourceVocabulary.nothingWaitingToSync),
            (WaitingSnapshot(screenshotsHoldMore: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(calendarHoldsMore: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(failed: 1, hasRefusedItem: true, screenshotsHoldMore: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(failed: 1, hasRefusedItem: true, calendarHoldsMore: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(photosHoldMore: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(foldersHoldMore: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(obsidianHoldsMore: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(obsidianHoldsMore: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(keepsGlow: true, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
            (WaitingSnapshot(mobileKnown: false, journalHasTakenIn: true), SourceVocabulary.connectedLabel, nil),
        ] as [(WaitingSnapshot, String, String?)] {
            let lead = StatusPaneLead.resolve(
                pillState: .caughtUp, waitingTotal: waiting.total, showsConnectionDetails: true, quiet: waiting.quiet
            )
            XCTAssertEqual(lead.headline, headline, "\(waiting)")
            XCTAssertEqual(lead.subline, subline, "\(waiting)")
            XCTAssertEqual(lead.isHeld, waiting.quiet == .holding, "\(waiting)")
        }
    }

    func testAJournalThatTookNothingInChangesOnlyTheCaughtUpLead() {
        for state in [HomeStatusPillState.syncing, .waiting, .offline, .connecting, .stalled, .refused,
                      .awaitingMarkConfirmation, .importsNeedAttention, .importsReadyToReview(1)] {
            for waiting in [0, 2] {
                XCTAssertEqual(
                    StatusPaneLead.resolve(pillState: state, waitingTotal: waiting, showsConnectionDetails: true, quiet: .nothingYet),
                    StatusPaneLead.resolve(pillState: state, waitingTotal: waiting, showsConnectionDetails: true, quiet: .caughtUp)
                )
            }
        }
    }

    func testStatusPaneLeadSeparatesActiveSyncingFromCalmWaiting() {
        let syncingLead = StatusPaneLead.resolve(
            pillState: .syncing,
            waitingTotal: 2,
            showsConnectionDetails: true
        )
        XCTAssertEqual(
            syncingLead.lead,
            .count(count: 2, caption: nil, statusLine: SourceVocabulary.syncingToYourJournal)
        )
        XCTAssertEqual(syncingLead.region.accessibilityIdentifier, "shell.pane.status.connected")

        let lingeringLead = StatusPaneLead.resolve(
            pillState: .syncing,
            waitingTotal: 0,
            showsConnectionDetails: true
        )
        XCTAssertEqual(lingeringLead.lead, .headline(SourceVocabulary.syncingToYourJournal))

        let waitingLead = StatusPaneLead.resolve(
            pillState: .waiting,
            waitingTotal: 2,
            showsConnectionDetails: true
        )
        XCTAssertEqual(
            waitingLead.lead,
            .count(count: 2, caption: SourceVocabulary.waitingToSync, statusLine: SourceVocabulary.connectedLabel)
        )
        XCTAssertEqual(
            waitingLead.region,
            .status(
                title: SourceVocabulary.connectedLabel,
                identifier: "shell.pane.status.connected",
                accessibilityValue: SourceVocabulary.connectedLabel
            )
        )
    }

    func testStatusPaneAwaitingMarkConfirmationMarkup() throws {
        let text = try StringCatalogTestSource.read(
            StringLiteralGrepSupport.worktreeRoot()
                .appendingPathComponent("Sources/Home/StatusPane.swift")
        )

        XCTAssertTrue(text.contains("shell.pane.status.awaitingMarkConfirmation"))
        XCTAssertFalse(text.contains("shell.pane.status.confirmMark"))
        XCTAssertTrue(text.contains("confirmMarkTapped()"))
        XCTAssertTrue(text.contains("leadModel.subline"))
        XCTAssertTrue(text.contains("leadModel.showsStandingSyncFootnote"))
    }

    func testVisibleIntakeRowsFiltersEmptyRowsStructurallyWhenUnpaired() {
        let emptyRows = [
            SourceIntakeStatusRow(id: "audio", name: "audio", soFar: "localized-empty", last: nil, destination: .source(.audio)),
            SourceIntakeStatusRow(id: "location", name: "location", soFar: "localized-empty", last: nil, destination: .source(.location)),
        ]
        let mixedRows = [
            SourceIntakeStatusRow(id: "audio", name: "audio", soFar: "5 minutes", last: "just now", destination: .source(.audio)),
            SourceIntakeStatusRow(id: "location", name: "location", soFar: "nothing yet", last: nil, destination: .source(.location)),
        ]

        XCTAssertTrue(StatusPane.visibleIntakeRows(emptyRows, isPaired: false).isEmpty)
        XCTAssertEqual(StatusPane.visibleIntakeRows(mixedRows, isPaired: false).map(\.id), ["audio"])
        XCTAssertEqual(StatusPane.visibleIntakeRows(emptyRows, isPaired: true).map(\.id), ["audio", "location"])
        XCTAssertEqual(StatusPane.visibleIntakeRows(mixedRows, isPaired: true).map(\.id), ["audio", "location"])
    }

    func testUnpairedStatusLeadUsesOnThisDeviceWhileMismatchKeepsNotPaired() {
        let lead = StatusPaneLead.resolve(
            pillState: .notPaired,
            waitingTotal: 0,
            showsConnectionDetails: false
        )
        XCTAssertEqual(lead.lead, .headline("on this device"))
        XCTAssertEqual(
            lead.region,
            .status(title: "on this device", identifier: "shell.pane.status.degraded", accessibilityValue: "on this device")
        )
        XCTAssertEqual(SourceVocabulary.journalMarkMismatchTitle, "not paired")
    }

    func testRefusedImportWaitsUnlessItFailed() {
        func subline(failed: Int) -> String? {
            StatusPane.resolveImportStatusRowSubline(failedCount: failed, isPairingRefused: true,
                pendingCount: 1, liveReadyToReviewCount: 0, reviewExpiredCount: 0,
                resumablePhases: [.sending], inFlightCount: 0)
        }
        XCTAssertEqual(subline(failed: 0), AppStrings.ios_app_importtilewaitingforjournal())
        XCTAssertEqual(subline(failed: 1), AppStrings.ios_app_importstatusleadattention())
    }

    @MainActor
    func testImportStatusRowSublineSeparatesLiveReviewsFromExpiredHolds() {
        let expiredOnly = StatusPane.resolveImportStatusRowSubline(
            failedCount: 0,
            isPairingRefused: false,
            pendingCount: 0,
            liveReadyToReviewCount: 0,
            reviewExpiredCount: 1,
            resumablePhases: [],
            inFlightCount: 0
        )
        XCTAssertEqual(expiredOnly, AppStrings.ios_app_importexpired())

        let mixedLiveAndExpired = StatusPane.resolveImportStatusRowSubline(
            failedCount: 0,
            isPairingRefused: false,
            pendingCount: 0,
            liveReadyToReviewCount: 1,
            reviewExpiredCount: 2,
            resumablePhases: [],
            inFlightCount: 0
        )
        XCTAssertEqual(mixedLiveAndExpired, AppStrings.ios_app_importstatuspillready(1))

        let pendingOverExpired = StatusPane.resolveImportStatusRowSubline(
            failedCount: 0,
            isPairingRefused: false,
            pendingCount: 1,
            liveReadyToReviewCount: 0,
            reviewExpiredCount: 1,
            resumablePhases: [],
            inFlightCount: 0
        )
        XCTAssertEqual(pendingOverExpired, AppStrings.ios_app_importwaitingdetail())
    }

    @MainActor
    func testWaitingQuietPrecedenceDeliveryConfirmationWatchAndWidgetPresentations() throws {
        // 1. Holding outranks nothingYet (failed / hasRefusedItem / !journalHasTakenIn) and caughtUp.
        let holdingCases: [WaitingSnapshot] = [
            WaitingSnapshot(keepsGlow: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(hiddenFolders: 1, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(failed: 1, foldersHoldMore: true, hasRefusedItem: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(failed: 1, photosHoldMore: true, hasRefusedItem: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(failed: 1, hasRefusedItem: true, obsidianHoldsMore: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(failed: 1, hasRefusedItem: true, screenshotsHoldMore: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(failed: 1, hasRefusedItem: true, calendarHoldsMore: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(failed: 1, mobileKnown: false, hasRefusedItem: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(safariKnown: false, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
        ]
        for snapshot in holdingCases {
            XCTAssertEqual(snapshot.quiet, .holding, "\(snapshot)")
            XCTAssertFalse(snapshot.canSayWatchCaughtUp, "\(snapshot)")
            XCTAssertFalse(snapshot.canConfirmDelivery, "\(snapshot)")
        }

        // 2. Refused or failed items prevent caughtUp, watch caughtUp, and delivery confirmation.
        let quietNothingYetCases: [WaitingSnapshot] = [
            WaitingSnapshot(journalHasTakenIn: false, journalHasTakenInFromWatch: true),
            WaitingSnapshot(failed: 1, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(hasRefusedItem: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
            WaitingSnapshot(failed: 1, hasRefusedItem: true, journalHasTakenIn: true, journalHasTakenInFromWatch: true),
        ]
        for snapshot in quietNothingYetCases {
            XCTAssertEqual(snapshot.quiet, .nothingYet, "\(snapshot)")
            XCTAssertFalse(snapshot.canSayWatchCaughtUp, "\(snapshot)")
            XCTAssertFalse(snapshot.canConfirmDelivery, "\(snapshot)")
        }

        // 3. Cleared state with delivery enables caughtUp, watch caughtUp, and delivery confirmation.
        let clear = WaitingSnapshot(journalHasTakenIn: true, journalHasTakenInFromWatch: true)
        XCTAssertEqual(clear.quiet, .caughtUp)
        XCTAssertTrue(clear.canSayWatchCaughtUp)
        XCTAssertTrue(clear.canConfirmDelivery)

        // 4. Imports needing attention keep precedence in StatusPaneLead over quiet states.
        for quiet in [WaitingQuiet.caughtUp, .nothingYet, .holding] {
            let lead = StatusPaneLead.resolve(
                pillState: .importsNeedAttention,
                waitingTotal: 0,
                showsConnectionDetails: true,
                quiet: quiet
            )
            XCTAssertEqual(lead.headline, AppStrings.ios_app_importstatusleadattention(), "\(quiet)")
            XCTAssertEqual(lead.subline, AppStrings.ios_app_importstatusleadattentionsubline(), "\(quiet)")
            XCTAssertFalse(lead.isHeld, "\(quiet)")
        }

        // 5. Widget snapshot presentation reflects refused -> .connected and cleared -> .caughtUp.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StatusPaneWidgetTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mirror = AppGroupMirror(rootURLProvider: { root }, reloadTimelines: {})
        let pairing = AppGroupMirror.PairingSnapshot(journalName: "Home", isPaired: true)
        let sources: [SourceKind: SourceState] = [.observer: .off]

        let refusedSnapshot = WaitingSnapshot(hasRefusedItem: true, journalHasTakenIn: true)
        XCTAssertEqual(refusedSnapshot.quiet, .nothingYet)
        try writeObserverWidgetSnapshot(
            mirror: mirror,
            pairing: pairing,
            microphonePermission: .granted,
            session: .notLive,
            sourceStates: sources,
            backlogCount: refusedSnapshot.total,
            awaitingMarkConfirmation: false,
            backlogKnown: refusedSnapshot.isKnown,
            hasPendingFolderFiles: refusedSnapshot.hasPendingFolderFiles,
            canSayCaughtUp: refusedSnapshot.quiet == .caughtUp
        ).get()
        let refusedStored = mirror.snapshot()
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: refusedStored, sourceKind: .observer), .connected)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: refusedStored), .connected)
        XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: refusedStored), .connected)

        try writeObserverWidgetSnapshot(
            mirror: mirror,
            pairing: pairing,
            microphonePermission: .granted,
            session: .notLive,
            sourceStates: sources,
            backlogCount: clear.total,
            awaitingMarkConfirmation: false,
            backlogKnown: clear.isKnown,
            hasPendingFolderFiles: clear.hasPendingFolderFiles,
            canSayCaughtUp: clear.quiet == .caughtUp
        ).get()
        let clearedStored = mirror.snapshot()
        XCTAssertEqual(ObserverStatusPresentations.small(snapshot: clearedStored, sourceKind: .observer), .caughtUp)
        XCTAssertEqual(ObserverStatusPresentations.medium(snapshot: clearedStored), .caughtUp)
        XCTAssertEqual(ObserverStatusPresentations.circular(snapshot: clearedStored), .caughtUp)
    }

    private static func slice(in text: String, from startToken: String, to endToken: String) throws -> Substring {
        let start = try XCTUnwrap(text.range(of: startToken))
        let remaining = text[start.lowerBound...]
        let end = try XCTUnwrap(remaining.range(of: endToken))
        return text[start.lowerBound..<end.lowerBound]
    }
}
