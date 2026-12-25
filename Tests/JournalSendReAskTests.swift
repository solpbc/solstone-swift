// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SolstoneSPL
import SwiftUI
import XCTest

nonisolated final class JournalSendReAskTests: XCTestCase {
    @MainActor
    func testHeldJournalReAskDecisionShouldPresent() {
        let emptyArgs: [String] = []

        // True case
        XCTAssertTrue(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .active,
                tunnelState: .connected(localPort: 7071, via: .lan),
                isPaired: true,
                journalSendConfirmed: false,
                presenceCount: 0,
                isShowingPairingSheet: false
            )
        )

        // False: background or inactive
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .background,
                tunnelState: .connected(localPort: 7071, via: .lan),
                isPaired: true,
                journalSendConfirmed: false,
                presenceCount: 0,
                isShowingPairingSheet: false
            )
        )
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .inactive,
                tunnelState: .connected(localPort: 7071, via: .lan),
                isPaired: true,
                journalSendConfirmed: false,
                presenceCount: 0,
                isShowingPairingSheet: false
            )
        )

        // False: tunnelState not connected
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .active,
                tunnelState: .connecting,
                isPaired: true,
                journalSendConfirmed: false,
                presenceCount: 0,
                isShowingPairingSheet: false
            )
        )
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .active,
                tunnelState: .waitingForHome,
                isPaired: true,
                journalSendConfirmed: false,
                presenceCount: 0,
                isShowingPairingSheet: false
            )
        )
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .active,
                tunnelState: .disconnected,
                isPaired: true,
                journalSendConfirmed: false,
                presenceCount: 0,
                isShowingPairingSheet: false
            )
        )

        // False: not paired
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .active,
                tunnelState: .connected(localPort: 7071, via: .lan),
                isPaired: false,
                journalSendConfirmed: false,
                presenceCount: 0,
                isShowingPairingSheet: false
            )
        )

        // False: already confirmed
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .active,
                tunnelState: .connected(localPort: 7071, via: .lan),
                isPaired: true,
                journalSendConfirmed: true,
                presenceCount: 0,
                isShowingPairingSheet: false
            )
        )

        // False: presenceCount > 0
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .active,
                tunnelState: .connected(localPort: 7071, via: .lan),
                isPaired: true,
                journalSendConfirmed: false,
                presenceCount: 1,
                isShowingPairingSheet: false
            )
        )

        // False: showing pairing sheet
        XCTAssertFalse(
            HeldJournalReAskDecision.shouldPresent(
                arguments: emptyArgs,
                scenePhase: .active,
                tunnelState: .connected(localPort: 7071, via: .lan),
                isPaired: true,
                journalSendConfirmed: false,
                presenceCount: 0,
                isShowingPairingSheet: true
            )
        )

        // False: test arguments
        for testArg in ["--ui-test", "--integration-test", "--integration-test-live"] {
            XCTAssertFalse(
                HeldJournalReAskDecision.shouldPresent(
                    arguments: [testArg],
                    scenePhase: .active,
                    tunnelState: .connected(localPort: 7071, via: .lan),
                    isPaired: true,
                    journalSendConfirmed: false,
                    presenceCount: 0,
                    isShowingPairingSheet: false
                )
            )
        }
    }

    @MainActor
    func testPairFlowViewConfirmHeldJournalRendersConnectingFirstAndCompletesViaYes() async throws {
        let onboardingSuite = "test.onboarding.\(UUID().uuidString)"
        let onboardingDefaults = UserDefaults(suiteName: onboardingSuite)!
        onboardingDefaults.removePersistentDomain(forName: onboardingSuite)
        let files = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        defer {
            onboardingDefaults.removePersistentDomain(forName: onboardingSuite)
            try? FileManager.default.removeItem(at: files)
            // The screen keeps the mark it derives in the standard defaults.
            JournalMarkStore().clear()
        }

        let pairing = StoredPairing(
            instanceID: "inst-held",
            homeLabel: "Home",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))",
            clientCertPEM: CertlessTrustConstants.leafPEM,
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .unavailable,
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 7071, scope: "")],
            pairedAt: Date()
        )

        let confirmationStore = JournalSendConfirmationStore.memory(initialMarker: true)
        let credentialStore = PairingCredentialStore(
            confirmationStore: confirmationStore,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(
            confirmationStore: confirmationStore,
            store: credentialStore,
            endpointCache: EndpointCache(fileURL: files.appendingPathComponent("endpoints.json")),
            appGroupMirror: AppGroupMirror(rootURLProvider: { files })
        )
        try appConfig.applyPairing(pairing)

        let flow = OnboardingFlow(defaults: onboardingDefaults)
        XCTAssertFalse(flow.isCompleted)

        // Every queued upload asks this resolver where to go. JournalSendHoldTests runs the queue
        // itself against the same answers.
        let resolver = LoopbackTransferEndpointResolver(credentials: credentialStore, confirmation: confirmationStore)
        await resolver.update(activeLocalPort: 7071)
        let upload = TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest")
        let release = JournalSendRelease(
            credentialStore: credentialStore,
            confirmationStore: confirmationStore,
            transferEngine: TransferEngine(
                spool: TransferSpool(rootURL: files),
                transport: TransferTransport(),
                endpointResolver: resolver
            ),
            foregroundDrainGate: ForegroundDrainGate(drive: {})
        )

        let presence = PairFlowPresence()
        let handoff = PairingHandoffState()
        let waitingLink = "https://go.solstone.app/p#waiting"
        handoff.stagedDraft = waitingLink
        let tunnel = TunnelManager(
            transport: MockCFTunnelTransport(),
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )

        var renderedPhases: [PairFlowPhase] = []
        var scanPhaseMountedCount = 0
        var pairOperationCount = 0
        let asksAboutTheMark = XCTestExpectation(description: "the screen asks about the held journal's mark")
        asksAboutTheMark.assertForOverFulfill = false

        let view = PairFlowView(
            startMode: .confirmHeldJournal,
            pairOperation: { _, _, _, _ in
                pairOperationCount += 1
                throw PairError.pairingWindowClosed
            },
            onRenderPhase: { phase in
                renderedPhases.append(phase)
                if case .confirm = phase { asksAboutTheMark.fulfill() }
            },
            onScanPhaseMounted: {
                scanPhaseMountedCount += 1
            },
            onBack: {},
            onComplete: { flow.completeViaPairing() }
        )
        .environment(appConfig)
        .environment(release)
        .environment(presence)
        .environment(handoff)
        .environment(tunnel)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        await fulfillment(of: [asksAboutTheMark], timeout: 10)
        window.layoutIfNeeded()
        await Task.yield()

        // Asked, not answered: nothing may go to this journal yet, and the pairing link stays staged.
        XCTAssertEqual(renderedPhases.first, .connecting)
        XCTAssertFalse(renderedPhases.contains(.pairing))
        XCTAssertEqual(scanPhaseMountedCount, 0)
        XCTAssertEqual(pairOperationCount, 0)
        XCTAssertEqual(handoff.stagedDraft, waitingLink)
        XCTAssertFalse(flow.isCompleted)
        XCTAssertTrue(appConfig.awaitingMarkConfirmation)
        let held = await resolver.resolve(upload)
        XCTAssertEqual(held, .unavailable("journal-send-held"))

        let gate = PairFlowCompletionGate()
        let didComplete = completeJournalSend(
            release: release,
            appConfig: appConfig,
            gate: gate,
            onComplete: {
                flow.completeViaPairing()
            }
        )

        XCTAssertTrue(didComplete)
        XCTAssertTrue(flow.isCompleted)
        XCTAssertTrue(appConfig.journalSendConfirmed)
        guard case .available(let endpoint) = await resolver.resolve(upload) else {
            return XCTFail("a confirmed journal must resolve")
        }
        XCTAssertEqual(endpoint.dispatchOwner?.journalInstanceID, pairing.instanceID)
    }
}
