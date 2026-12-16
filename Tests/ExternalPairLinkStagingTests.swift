// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SolstoneSPL
import XCTest

@MainActor
final class ExternalPairLinkStagingTests: XCTestCase {
    private func makeIsolatedEnvironment() -> (OnboardingFlow, AppConfig, UserDefaults, String) {
        let suiteName = "ExternalPairLinkStagingTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let onboarding = OnboardingFlow(defaults: defaults)

        let confirmationStore = JournalSendConfirmationStore.memory()
        let credentialStore = PairingCredentialStore(
            confirmationStore: confirmationStore,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(
            confirmationStore: confirmationStore,
            store: credentialStore
        )
        return (onboarding, appConfig, defaults, suiteName)
    }

    func testJournalLinkColdAndWarmIntakeDuringPairingKeepsItsOwnTarget() throws {
        let (_, appConfig, defaults, suiteName) = self.makeIsolatedEnvironment()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pending = PendingJournalOpenState()
        let handoff = PairingHandoffState()
        handoff.pairingInProgress = true
        _ = ExternalPairLinkQueue.shared.drain()
        let url = try XCTUnwrap(URL(string: "https://go.solstone.app/j#AbC-_~173012"))
        ExternalPairLinkQueue.shared.enqueue(ExternalPairLinkIntake.collect(urlContextURLs: [], browsingWebURLs: [url]))
        for coldURL in ExternalPairLinkQueue.shared.drain() {
            ExternalPairLinkIntake.handle(url: coldURL, pairingHandoff: handoff, appConfig: appConfig, pendingJournalOpen: pending)
        }
        let first = try XCTUnwrap(pending.request)
        XCTAssertEqual(first.path, "/app/open/AbC-_~173012")
        XCTAssertNil(pending.consume(pairingPresented: true))
        XCTAssertNil(handoff.stagedDraft)
        XCTAssertNil(handoff.pairURLError)
        XCTAssertFalse(appConfig.isPaired)
        ExternalPairLinkIntake.handle(url: url, pairingHandoff: handoff, appConfig: appConfig, pendingJournalOpen: pending)
        XCTAssertNotEqual(pending.request?.id, first.id)
        XCTAssertEqual(pending.consume(pairingPresented: false)?.path, first.path)
        ExternalPairLinkIntake.handle(
            url: try XCTUnwrap(URL(string: "solstone://open#abc=bad")),
            pairingHandoff: handoff, appConfig: appConfig, pendingJournalOpen: pending
        )
        XCTAssertTrue(pending.showsInvalidLinkNotice)
        XCTAssertNil(pending.request)
        XCTAssertNil(handoff.pairURLError)
    }

    func testStageExternalLinkWithAliasAndCanonicalHTTPS() {
        let (onboarding, appConfig, defaults, suiteName) = self.makeIsolatedEnvironment()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let handoff = PairingHandoffState()
        let aliasURL = URL(string: "solstone://pair#\(UniversalLinkRouterTests.canonicalBlob)")!
        let aliasStaged = handoff.stageExternalLink(aliasURL)

        #if DEBUG && SOLSTONE_SPL2
        XCTAssertFalse(aliasStaged)
        XCTAssertNil(handoff.stagedDraft)
        #else
        XCTAssertTrue(aliasStaged)
        XCTAssertEqual(handoff.stagedDraft, aliasURL.absoluteString)
        #endif
        XCTAssertNil(handoff.pairURL)
        XCTAssertFalse(appConfig.journalSendConfirmed)
        XCTAssertFalse(onboarding.isCompleted)

        let relayHTTPS = URL(string: "https://go.solstone.app/p#\(UniversalLinkRouterTests.wellKnownRelayBlob)")!
        let relayStaged = handoff.stageExternalLink(relayHTTPS)

        XCTAssertTrue(relayStaged)
        XCTAssertEqual(handoff.stagedDraft, relayHTTPS.absoluteString)
        XCTAssertNil(handoff.pairURL)
        XCTAssertFalse(appConfig.journalSendConfirmed)
        XCTAssertFalse(onboarding.isCompleted)
    }

    private var acceptedURL: URL {
        #if DEBUG && SOLSTONE_SPL2
        URL(string: "https://go.solstone.app/p#\(UniversalLinkRouterTests.canonicalBlob)")!
        #else
        URL(string: "solstone://pair#\(UniversalLinkRouterTests.canonicalBlob)")!
        #endif
    }

    func testSecondCallWithSameURLLeavesPairURLNilAndSingleDraft() {
        let handoff = PairingHandoffState()
        let url = self.acceptedURL

        XCTAssertTrue(handoff.stageExternalLink(url))
        XCTAssertEqual(handoff.stagedDraft, url.absoluteString)
        XCTAssertNil(handoff.pairURL)

        XCTAssertTrue(handoff.stageExternalLink(url))
        XCTAssertEqual(handoff.stagedDraft, url.absoluteString)
        XCTAssertNil(handoff.pairURL)
    }

    func testColdCollectAndStageThenWarmIntakeLeavesOneDraftAndPairURLNil() {
        let (_, appConfig, defaults, suiteName) = self.makeIsolatedEnvironment()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        _ = ExternalPairLinkQueue.shared.drain()
        let handoff = PairingHandoffState()
        let url = self.acceptedURL

        let collected = ExternalPairLinkIntake.collect(urlContextURLs: [url], browsingWebURLs: [])
        XCTAssertEqual(collected, [url])

        ExternalPairLinkQueue.shared.enqueue(collected)
        let drained = ExternalPairLinkQueue.shared.drain()

        for url in drained {
            ExternalPairLinkIntake.handle(url: url, pairingHandoff: handoff, appConfig: appConfig)
        }
        XCTAssertEqual(handoff.stagedDraft, url.absoluteString)
        XCTAssertNil(handoff.pairURL)

        ExternalPairLinkIntake.handle(url: url, pairingHandoff: handoff, appConfig: appConfig)
        XCTAssertEqual(handoff.stagedDraft, url.absoluteString)
        XCTAssertNil(handoff.pairURL)
    }

    func testBusyStatesRefuseStagingAndLeaveStateUnchanged() {
        let url = self.acceptedURL

        // 1. externalLinkAttemptInFlight
        let handoff1 = PairingHandoffState()
        handoff1.stagedDraft = "initial-1"
        handoff1.externalLinkAttemptInFlight = true
        XCTAssertFalse(handoff1.stageExternalLink(url))
        XCTAssertEqual(handoff1.stagedDraft, "initial-1")
        XCTAssertNil(handoff1.pairURL)

        // 2. heldMarkConfirmation
        let handoff2 = PairingHandoffState()
        handoff2.stagedDraft = "initial-2"
        handoff2.heldMarkConfirmation = true
        XCTAssertFalse(handoff2.stageExternalLink(url))
        XCTAssertEqual(handoff2.stagedDraft, "initial-2")
        XCTAssertNil(handoff2.pairURL)

        // 3. pairingInProgress
        let handoff3 = PairingHandoffState()
        handoff3.stagedDraft = "initial-3"
        handoff3.pairingInProgress = true
        XCTAssertFalse(handoff3.stageExternalLink(url))
        XCTAssertEqual(handoff3.stagedDraft, "initial-3")
        XCTAssertNil(handoff3.pairURL)
    }

    func testSolstoneDeepLinksNotClaimedByStageExternalLink() {
        let handoff = PairingHandoffState()

        let journalURL = URL(string: "solstone://journal")!
        XCTAssertFalse(handoff.stageExternalLink(journalURL))
        XCTAssertNil(handoff.stagedDraft)
        XCTAssertNil(handoff.pairURL)
        XCTAssertEqual(SolstoneDeepLink.parse(journalURL), .journal)

        let stopURL = URL(string: "solstone://observer/stop")!
        XCTAssertFalse(handoff.stageExternalLink(stopURL))
        XCTAssertNil(handoff.stagedDraft)
        XCTAssertNil(handoff.pairURL)
        XCTAssertEqual(SolstoneDeepLink.parse(stopURL), .observerStop)
    }

    func testJournalRootDeepLinkIntakePreservesVisibleAndIgnoresMalformedWithoutTouchingPairing() throws {
        let (_, appConfig, defaults, suiteName) = self.makeIsolatedEnvironment()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for raw in ["solstone://journal", "solstone://journal/", "SOLSTONE://JOURNAL", "SolStone://Journal/"] {
            let pending = PendingJournalOpenState()
            let handoff = PairingHandoffState()
            ExternalPairLinkIntake.handle(
                url: try XCTUnwrap(URL(string: raw)),
                pairingHandoff: handoff,
                appConfig: appConfig,
                pendingJournalOpen: pending
            )
            let request = try XCTUnwrap(pending.request, "expected pending open for \(raw)")
            XCTAssertEqual(request.path, "/")
            XCTAssertTrue(request.preserveIfVisible)
            XCTAssertFalse(pending.showsInvalidLinkNotice)
            XCTAssertNil(handoff.stagedDraft)
            XCTAssertNil(handoff.pairURL)
            XCTAssertNil(handoff.pairURLError)
        }

        for malformed in [
            "solstone://journal/open",
            "solstone://journal?x=1",
            "solstone://journal#frag",
            "solstone://user@journal",
            "solstone://user:pass@journal",
            "solstone://pair@journal",
            "solstone://journal:443",
        ] {
            let pending = PendingJournalOpenState()
            let handoff = PairingHandoffState()
            ExternalPairLinkIntake.handle(
                url: try XCTUnwrap(URL(string: malformed)),
                pairingHandoff: handoff,
                appConfig: appConfig,
                pendingJournalOpen: pending
            )
            XCTAssertNil(pending.request, "expected no open for \(malformed)")
            XCTAssertFalse(pending.showsInvalidLinkNotice, "expected no invalid alert for \(malformed)")
            XCTAssertNil(handoff.stagedDraft)
            XCTAssertNil(handoff.pairURL)
            XCTAssertNil(handoff.pairURLError)
        }
    }

    func testPercentEncodedAliasShowsErrorWithoutStoringDraft() {
        let handoff = PairingHandoffState()
        let badAlias = URL(string: "solstone://pair#%30" + UniversalLinkRouterTests.canonicalBlob.dropFirst())!

        #if DEBUG && SOLSTONE_SPL2
        XCTAssertFalse(handoff.stageExternalLink(badAlias))
        XCTAssertNil(handoff.pairURLError)
        #else
        XCTAssertTrue(handoff.stageExternalLink(badAlias))
        XCTAssertNotNil(handoff.pairURLError)
        #endif
        XCTAssertNil(handoff.stagedDraft)
        XCTAssertNil(handoff.pairURL)
    }

    func testPersistedUnansweredMarkRejectsArrivalAfterPresentationFlagsClear() throws {
        let (_, appConfig, defaults, suiteName) = self.makeIsolatedEnvironment()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pairing = StoredPairing(
            instanceID: "held-journal", homeLabel: "Home", relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))",
            clientCertPEM: CertlessTrustConstants.leafPEM, clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM, relayEnrollment: .unavailable,
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 7071, scope: "")], pairedAt: Date()
        )
        try appConfig.applyPairing(pairing)
        XCTAssertTrue(appConfig.awaitingMarkConfirmation)
        let handoff = PairingHandoffState()
        ExternalPairLinkIntake.handle(
            url: self.acceptedURL,
            pairingHandoff: handoff, appConfig: appConfig
        )
        XCTAssertNil(handoff.stagedDraft)
        XCTAssertNil(handoff.pairURL)
        XCTAssertNil(handoff.pairURLError)
        XCTAssertTrue(appConfig.awaitingMarkConfirmation)
        XCTAssertEqual(appConfig.loadStoredPairing()?.instanceID, pairing.instanceID)
    }
}
