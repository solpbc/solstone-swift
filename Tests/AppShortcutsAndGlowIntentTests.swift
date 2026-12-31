// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import AppIntents
import Foundation
import Observation
import SolstoneSPL
import SwiftUI
import UIKit
import XCTest

@MainActor
private final class ShortcutTestControlReloadSpy: ObserverCaptureControlReloading {
    private(set) var kinds: [String] = []
    func reloadControls(ofKind kind: String) { self.kinds.append(kind) }
}

@MainActor
private final class ShortcutTestObserverController: ObserverSessionControlling {
    var isCaptureActive = false
    var isCaptureStopping = false
    var currentMirrorSession: AppGroupMirror.SessionState = .notLive
    var permission: AppGroupMirror.MicrophonePermissionSnapshot = .granted
    private(set) var startCalls = 0
    private(set) var stopCalls = 0

    func currentMicrophonePermission() -> AppGroupMirror.MicrophonePermissionSnapshot { self.permission }

    func startCaptureSession(mode: ObserverMode) async -> Bool {
        self.startCalls += 1
        self.isCaptureActive = true
        self.currentMirrorSession = .live(mode: mode, startedAt: Date(timeIntervalSince1970: 1_776_144_500))
        return true
    }

    func stopCaptureSession() async -> Bool {
        self.stopCalls += 1
        self.isCaptureActive = false
        self.currentMirrorSession = .notLive
        return true
    }
}

@MainActor
private final class Signal {
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        guard !self.fired else { return }
        self.fired = true
        self.waiter?.resume()
        self.waiter = nil
    }

    func wait() async {
        if self.fired { return }
        await withCheckedContinuation { self.waiter = $0 }
    }
}

@MainActor
private final class Gate<Value: Sendable> {
    private var pending: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    func resume(returning value: Value) {
        if let waiter = self.waiter {
            self.waiter = nil
            waiter.resume(returning: value)
        } else {
            self.pending = value
        }
    }

    func wait() async -> Value {
        if let value = self.pending {
            self.pending = nil
            return value
        }
        return await withCheckedContinuation { self.waiter = $0 }
    }
}

@MainActor
private final class StubGlowShortcutOpener: GlowShortcutOpening {
    private(set) var requestedModes: [GlowStartMode] = []
    func requestOpen(mode: GlowStartMode) async throws {
        self.requestedModes.append(mode)
    }
}

@MainActor
@Observable
private final class GlowCoverHostTestModel {
    var hasBlockingPresentation = true
    var pairingBlocked = false
    var dismissCalls = 0
}

private struct GlowCoverHostTestWrapper: View {
    let model: GlowCoverHostTestModel
    let curtain: GlowCurtainCoordinator
    var body: some View {
        Color.clear
            .modifier(GlowCoverHost(
                isKeyScene: true,
                pairingBlocked: self.model.pairingBlocked,
                hasBlockingPresentation: self.model.hasBlockingPresentation,
                dismissBlockingPresentations: {
                    self.model.dismissCalls += 1
                    self.model.hasBlockingPresentation = false
                    self.model.pairingBlocked = true
                },
                dismissShelfIfOpen: {},
                dismissDelay: .milliseconds(40),
                curtain: self.curtain
            ))
    }
}

nonisolated final class AppShortcutsAndGlowIntentTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppShortcutsAndGlowIntentTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        self.suiteName = "AppShortcutsAndGlowIntentTests.\(UUID().uuidString)"
        UserDefaults(suiteName: self.suiteName)?.removePersistentDomain(forName: self.suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        self.tempDirectory = nil
        self.suiteName = nil
        super.tearDown()
    }

    private func makePairing() -> StoredPairing {
        StoredPairing(
            instanceID: try! CertChain.journalID(ofCAChainPEM: CertlessTrustConstants.caPEM),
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
    }

    @MainActor
    private func makeConfirmedConfig(
        pairing: StoredPairing,
        confirmed: Bool = true
    ) throws -> (AppConfig, PairingCredentialStore) {
        let confStore = JournalSendConfirmationStore.memory(initialRecord: nil, initialMarker: true)
        if confirmed {
            try confStore.writeRecord(for: pairing)
        }
        let store = PairingCredentialStore(
            confirmationStore: confStore,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )
        let config = AppConfig(confirmationStore: confStore, store: store)
        return (config, store)
    }

    @MainActor
    private func makeObserverManager(name: String) -> ObserverManager {
        let clock = MockObserverClock()
        let uploader = MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: self.tempDirectory.appendingPathComponent(name, isDirectory: true)),
            clock: clock
        )
        let engine = MobileSegmentEngine(uploader: uploader, clock: clock)
        return ObserverManager(
            recorder: MockObserverRecorder(),
            mobileSegmentEngine: engine,
            journalEvents: uploader.journalEvents,
            clock: clock,
            liveActivity: MockObserverLiveActivity(),
            defaults: UserDefaults(suiteName: self.suiteName)!
        )
    }

    @MainActor
    private func makeGlowSession(name: String, isolationRoot: URL) -> GlowSession {
        let mirror = TransferStatusMirror()
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: self.tempDirectory.appendingPathComponent(name + "-spool", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline")),
            statusMirror: mirror,
            maxConcurrent: 1,
            glowCapability: { _ in false }
        )
        return GlowSession(
            engine: engine,
            mirror: mirror,
            draftRoot: self.tempDirectory.appendingPathComponent(name + "-drafts", isDirectory: true),
            isolationRoot: isolationRoot
        )
    }

    // MARK: - Audio intents & discoverability

    @MainActor
    func testObserverCaptureIntentIsNotDiscoverableAndDedicatedIntentsHaveExpectedPolarity() async throws {
        XCTAssertFalse(ObserverCaptureIntent.isDiscoverable)
        XCTAssertTrue(StartAudioIntent.isDiscoverable)
        XCTAssertTrue(StopAudioIntent.isDiscoverable)
        XCTAssertEqual(StartAudioIntent.supportedModes, [.background, .foreground(.dynamic)])
        XCTAssertEqual(StopAudioIntent.supportedModes, [.background])
        XCTAssertTrue(StartAudioIntent.targetValue)
        XCTAssertFalse(StopAudioIntent.targetValue)

        // iOS ends the app when an AudioRecordingIntent finishes with audio on and no Live Activity,
        // which an owner can turn off. LiveActivityIntent is what runs these in the app.
        for intent in [ObserverCaptureIntent(), StartAudioIntent(), ToggleObserverCaptureIntent()] as [any AppIntent] {
            XCTAssertFalse(intent is any AudioRecordingIntent, "\(type(of: intent))")
            XCTAssertTrue(intent is any LiveActivityIntent, "\(type(of: intent))")
        }

        let mirrorRoot = self.tempDirectory.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        let mirror = AppGroupMirror(rootURLProvider: { mirrorRoot }, reloadTimelines: {})
        let controls = ShortcutTestControlReloadSpy()
        let controller = ShortcutTestObserverController()

        try await StartAudioIntent.execute(
            controller: controller,
            isForeground: false,
            canContinueInForeground: false,
            continueInForeground: { XCTFail("must not open the app when iOS says it can't") },
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(controller.startCalls, 1)
        XCTAssertEqual(controller.stopCalls, 0)
        XCTAssertTrue(controller.isCaptureActive)

        try await StopAudioIntent.execute(
            controller: controller,
            isForeground: false,
            mirror: mirror,
            controls: controls
        )
        XCTAssertEqual(controller.startCalls, 1)
        XCTAssertEqual(controller.stopCalls, 1)
        XCTAssertFalse(controller.isCaptureActive)
    }

    @MainActor
    func testOpenGlowIntentsDeclareForegroundImmediateAndPassExpectedMode() async throws {
        XCTAssertEqual(OpenGlowIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertEqual(OpenGlowKeyboardIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertEqual(OpenGlowIntent().mode, .voice)
        XCTAssertEqual(OpenGlowIntent(mode: .keyboard).mode, .keyboard)
        XCTAssertEqual(OpenGlowKeyboardIntent.targetMode, .keyboard)

        let opener = StubGlowShortcutOpener()
        try await OpenGlowIntent.execute(mode: .voice, opener: opener)
        try await OpenGlowIntent.execute(mode: .keyboard, opener: opener)
        try await OpenGlowKeyboardIntent.execute(opener: opener)
        XCTAssertEqual(opener.requestedModes, [.voice, .keyboard, .keyboard])
    }

    // MARK: - AppGlowShortcutOpener

    @MainActor
    func testAppGlowShortcutOpenerGuardsAndSettleRetry() async throws {
        let pending = PendingGlowOpenState()

        // Disabled -> notReady
        let disabled = AppGlowShortcutOpener(
            isEnabled: { false },
            isAgeBlocked: { false },
            isProtectedDataAvailable: { true },
            retrySettleIfNeeded: {},
            isPairedAndConfirmed: { true },
            preloadCachedBundle: { true },
            enqueue: { pending.enqueue(mode: $0) }
        )
        do {
            try await disabled.requestOpen(mode: .voice)
            XCTFail("expected notReady when disabled")
        } catch let error as GlowShortcutError {
            XCTAssertEqual(error, .notReady)
        }
        XCTAssertNil(pending.request)

        // Age blocked -> notAllowed (not GlowShortcutError)
        let ageBlocked = AppGlowShortcutOpener(
            isEnabled: { true },
            isAgeBlocked: { true },
            isProtectedDataAvailable: { true },
            retrySettleIfNeeded: {},
            isPairedAndConfirmed: { true },
            preloadCachedBundle: { true },
            enqueue: { pending.enqueue(mode: $0) }
        )
        do {
            try await ageBlocked.requestOpen(mode: .keyboard)
            XCTFail("expected error when age blocked")
        } catch is GlowShortcutError {
            XCTFail("age block must not masquerade as GlowShortcutError")
        } catch {
            // expected AppIntentError.Unrecoverable.notAllowed
        }
        XCTAssertNil(pending.request)

        // Locked wake (protected data unavailable, stale unpaired) -> notReady, not journalNotConnected
        let locked = AppGlowShortcutOpener(
            isEnabled: { true },
            isAgeBlocked: { false },
            isProtectedDataAvailable: { false },
            retrySettleIfNeeded: { XCTFail("must not retry settle while protected data unavailable") },
            isPairedAndConfirmed: { false },
            preloadCachedBundle: { true },
            enqueue: { pending.enqueue(mode: $0) }
        )
        do {
            try await locked.requestOpen(mode: .voice)
            XCTFail("expected notReady while locked")
        } catch let error as GlowShortcutError {
            XCTAssertEqual(error, .notReady)
        }
        XCTAssertNil(pending.request)

        // Unlocked, unpaired after retry -> journalNotConnected
        var retries = 0
        let unpaired = AppGlowShortcutOpener(
            isEnabled: { true },
            isAgeBlocked: { false },
            isProtectedDataAvailable: { true },
            retrySettleIfNeeded: { retries += 1 },
            isPairedAndConfirmed: { false },
            preloadCachedBundle: { true },
            enqueue: { pending.enqueue(mode: $0) }
        )
        do {
            try await unpaired.requestOpen(mode: .voice)
            XCTFail("expected journalNotConnected")
        } catch let error as GlowShortcutError {
            XCTAssertEqual(error, .journalNotConnected)
        }
        XCTAssertEqual(retries, 1)

        // Unlocked, stale -> retrySettleIfNeeded succeeds -> uncached -> notReady
        var settled = false
        let uncached = AppGlowShortcutOpener(
            isEnabled: { true },
            isAgeBlocked: { false },
            isProtectedDataAvailable: { true },
            retrySettleIfNeeded: { settled = true },
            isPairedAndConfirmed: { settled },
            preloadCachedBundle: { false },
            enqueue: { pending.enqueue(mode: $0) }
        )
        do {
            try await uncached.requestOpen(mode: .keyboard)
            XCTFail("expected notReady when uncached")
        } catch let error as GlowShortcutError {
            XCTAssertEqual(error, .notReady)
        }
        XCTAssertTrue(settled)
        XCTAssertNil(pending.request)

        // Unlocked, stale -> retrySettleIfNeeded succeeds -> cached -> enqueues
        settled = false
        let ready = AppGlowShortcutOpener(
            isEnabled: { true },
            isAgeBlocked: { false },
            isProtectedDataAvailable: { true },
            retrySettleIfNeeded: { settled = true },
            isPairedAndConfirmed: { settled },
            preloadCachedBundle: { true },
            enqueue: { pending.enqueue(mode: $0) }
        )
        try await ready.requestOpen(mode: .keyboard)
        XCTAssertTrue(settled)
        XCTAssertEqual(pending.request?.mode, .keyboard)
    }

    // MARK: - PendingGlowOpenState & GlowForegroundRouting

    @MainActor
    func testPendingGlowOpenStateConsumeMatchingPreservesNewerRequest() {
        let state = PendingGlowOpenState()
        let first = state.enqueue(mode: .voice)
        let second = state.enqueue(mode: .keyboard)

        XCTAssertNil(state.consume(matching: first.id))
        XCTAssertEqual(state.request?.id, second.id)
        XCTAssertEqual(state.consume(matching: second.id)?.mode, .keyboard)
        XCTAssertNil(state.request)

        // presentedCoverID matches strictly and ignores stale IDs.
        let coverA = UUID()
        let coverB = UUID()
        state.markCoverPresented(coverA)
        XCTAssertTrue(state.isCoverPresented)
        state.clearCoverPresented(matching: coverB)
        XCTAssertTrue(state.isCoverPresented)
        state.clearCoverPresented(matching: coverA)
        XCTAssertFalse(state.isCoverPresented)
        state.markCoverPresented(coverB)
        state.clearCoverPresented()
        XCTAssertFalse(state.isCoverPresented)

        state.enqueue(mode: .voice)
        state.clear()
        XCTAssertNil(state.request)
    }

    func testGlowForegroundRoutingCoversAllStates() {
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: false, isKeyScene: true, isCoverPresented: false, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .wait)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: false, isCoverPresented: false, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .wait)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: false, isCoverDismissing: true, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .wait)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: false, isCoverDismissing: false, deferredDismissInFlight: true, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .wait)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: false, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: true, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .drop)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: false, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: false, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .drop)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: true, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: true, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .switchActiveMode)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: true, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .wait)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: false, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: true, hasUnmanagedPresentedController: false), .dismissAndDefer)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: false, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: true), .wait)
        XCTAssertEqual(GlowForegroundRouting.decide(isActive: true, isKeyScene: true, isCoverPresented: false, isCoverDismissing: false, deferredDismissInFlight: false, pairingBlocked: false, isGlowReady: true, hasActiveGlowController: false, hasBlockingPresentation: false, hasUnmanagedPresentedController: false), .presentNow)
    }

    // MARK: - GlowLibrary.preloadCached

    @MainActor
    func testGlowLibraryPreloadCachedRestoresAndVerifiesAndBindsRevocationHooks() async throws {
        let pairing = self.makePairing()
        let (config, store) = try self.makeConfirmedConfig(pairing: pairing)
        let owner = try XCTUnwrap(GlowOwner(snapshot: store.snapshot()))

        let cache = GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-cache", isDirectory: true))
        _ = try await cache.admit(owner, supported: true, now: Date())

        let library = GlowLibrary(cache: cache)
        XCTAssertNil(library.bundle)
        XCTAssertFalse(library.supported)

        let loaded = await library.preloadCached(config: config)
        XCTAssertTrue(loaded)
        XCTAssertTrue(library.supported)
        XCTAssertNotNil(library.bundle)

        let verified = await library.verifyForOpen()
        XCTAssertTrue(verified)

        // Pairing revocation hook bound without prior `synchronize` unlinks the library.
        try store.clearPairing()
        XCTAssertFalse(library.supported)
        XCTAssertNil(library.bundle)
    }

    @MainActor
    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(2),
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("timed out waiting for: \(description)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    func testGlowLibraryPreloadCachedRejectsConcurrentWithdrawnAndUnconfirmed() async throws {
        let pairing = self.makePairing()
        let (unconfirmedConfig, _) = try self.makeConfirmedConfig(pairing: pairing, confirmed: false)
        let unconfirmedLibrary = GlowLibrary(cache: GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-unconf", isDirectory: true)))
        let unconfirmedLoaded = await unconfirmedLibrary.preloadCached(config: unconfirmedConfig)
        XCTAssertFalse(unconfirmedLoaded)

        let (config, store) = try self.makeConfirmedConfig(pairing: pairing, confirmed: true)
        let owner = try XCTUnwrap(GlowOwner(snapshot: store.snapshot()))
        let sampleBundle = try GlowBundle()

        // 1. Concurrent withdrawn(ownerID:) bumps revision -> preloadCached returns false without overwriting.
        let entered = Signal()
        let release = Gate<GlowBundle?>()
        let library = GlowLibrary(
            cache: GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-race", isDirectory: true)),
            cachedReader: { _ in
                await entered.fire()
                return await release.wait()
            }
        )

        let preloadTask = Task { @MainActor in
            await library.preloadCached(config: config)
        }
        await entered.wait()
        await library.withdrawn(ownerID: owner.id)
        release.resume(returning: sampleBundle)

        let result = await preloadTask.value
        XCTAssertFalse(result)
        XCTAssertFalse(library.supported)
        XCTAssertNil(library.bundle)

        // 2. Concurrent pairing clear (pairingGeneration change) -> preloadCached returns false.
        let (config2, store2) = try self.makeConfirmedConfig(pairing: pairing, confirmed: true)
        let entered2 = Signal()
        let release2 = Gate<GlowBundle?>()
        let library2 = GlowLibrary(
            cache: GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-pair-race", isDirectory: true)),
            cachedReader: { _ in
                await entered2.fire()
                return await release2.wait()
            }
        )
        let preloadTask2 = Task { @MainActor in
            await library2.preloadCached(config: config2)
        }
        await entered2.wait()
        try store2.clearPairing()
        release2.resume(returning: sampleBundle)
        let result2 = await preloadTask2.value
        XCTAssertFalse(result2)
        XCTAssertFalse(library2.supported)
        XCTAssertNil(library2.bundle)

        // 3. Concurrent synchronize (bumps generation, keeps revision) does NOT cause false notReady,
        //    and calling preloadCached while a refresh is active does NOT cancel the refresh.
        let (config3, store3) = try self.makeConfirmedConfig(pairing: pairing, confirmed: true)
        let cache3 = GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-sync-race", isDirectory: true))
        let owner3 = try XCTUnwrap(GlowOwner(snapshot: store3.snapshot()))
        _ = try await cache3.admit(owner3, supported: true, now: Date())
        let tunnel3 = TunnelManager(transport: MockCFTunnelTransport(), store: store3)
        let entered3 = Signal()
        let release3 = Gate<GlowBundle?>()
        let library3 = GlowLibrary(
            cache: cache3,
            cachedReader: { _ in
                await entered3.fire()
                return await release3.wait()
            }
        )
        let preloadTask3 = Task { @MainActor in
            await library3.preloadCached(config: config3)
        }
        await entered3.wait()
        library3.synchronize(config: config3, tunnel: tunnel3)
        XCTAssertTrue(library3.isRefreshActive)
        release3.resume(returning: sampleBundle)
        let result3 = await preloadTask3.value
        XCTAssertTrue(result3)
        XCTAssertTrue(library3.supported)
        XCTAssertNotNil(library3.bundle)
        XCTAssertTrue(library3.isRefreshActive)

        // 4. Calling preloadCached AFTER synchronize is already running does not cancel the active refresh.
        let (config4, store4) = try self.makeConfirmedConfig(pairing: pairing, confirmed: true)
        let cache4 = GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-sync-first", isDirectory: true))
        let owner4 = try XCTUnwrap(GlowOwner(snapshot: store4.snapshot()))
        _ = try await cache4.admit(owner4, supported: true, now: Date())
        let tunnel4 = TunnelManager(transport: MockCFTunnelTransport(), store: store4)
        let library4 = GlowLibrary(cache: cache4)
        library4.synchronize(config: config4, tunnel: tunnel4)
        XCTAssertTrue(library4.isRefreshActive)
        let result4 = await library4.preloadCached(config: config4)
        XCTAssertTrue(result4)
        XCTAssertTrue(library4.isRefreshActive)

        // 5. Calling preloadCached while an unlink() purge is in flight awaits purge completion first.
        let (config5, store5) = try self.makeConfirmedConfig(pairing: pairing, confirmed: true)
        let purgeEntered = Signal()
        let purgeRelease = Signal()
        let library5 = GlowLibrary(
            cache: GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-purge-wait", isDirectory: true)),
            clearCached: {
                await purgeEntered.fire()
                await purgeRelease.wait()
            }
        )
        _ = await library5.preloadCached(config: config5) // binds store hooks
        try store5.clearPairing() // triggers unlink() -> purge
        await purgeEntered.wait()

        var preload5Finished = false
        let preloadTask5 = Task { @MainActor in
            let ok = await library5.preloadCached(config: config5)
            preload5Finished = true
            return ok
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(preload5Finished, "preloadCached must wait for in-flight unlink purge")
        purgeRelease.fire()
        let result5 = await preloadTask5.value
        XCTAssertFalse(result5)
    }

    // MARK: - GlowSession.acquire awaits finishing

    @MainActor
    func testGlowSessionAcquireAwaitsFinishingAndRejectsActiveLease() async throws {
        let isolationRoot = self.tempDirectory.appendingPathComponent("glow-iso", isDirectory: true)
        try FileManager.default.createDirectory(at: isolationRoot, withIntermediateDirectories: true)
        let observer = self.makeObserverManager(name: "glow-session-obs")
        let session = self.makeGlowSession(name: "glow-session", isolationRoot: isolationRoot)

        let first = UUID()
        let second = UUID()
        let third = UUID()
        let acquiredFirst = await session.acquire(first, observer: observer)
        XCTAssertTrue(acquiredFirst)

        // Active lease (not finishing) rejects immediately.
        let rejectedWhileActive = await session.acquire(second, observer: observer)
        XCTAssertFalse(rejectedWhileActive)

        // Hold finish behind `hidden` signal; acquire(third) must await teardown and succeed without spinning.
        let hiddenSignal = Signal()
        let hidden = Task { @MainActor in
            await hiddenSignal.wait()
        }
        session.finish(first, capture: nil, hidden: hidden)

        var thirdCompleted = false
        let thirdTask = Task { @MainActor in
            let ok = await session.acquire(third, observer: observer)
            thirdCompleted = true
            return ok
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(thirdCompleted)

        hiddenSignal.fire()
        let acquiredThird = await thirdTask.value
        XCTAssertTrue(acquiredThird)

        session.finish(third, capture: nil)
        await session.waitForFinish()
    }

    // MARK: - GlowController permission & mode lifecycle

    @MainActor
    func testGlowControllerMidSessionPermissionAndDeactivationLifecycle() async throws {
        let isolationRoot = self.tempDirectory.appendingPathComponent("glow-ctrl-iso", isDirectory: true)
        try FileManager.default.createDirectory(at: isolationRoot, withIntermediateDirectories: true)
        let observer = self.makeObserverManager(name: "glow-ctrl-obs")
        let session = self.makeGlowSession(name: "glow-ctrl", isolationRoot: isolationRoot)
        let library = GlowLibrary(cache: GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-ctrl-cache", isDirectory: true)))

        var micStatus: AVAudioApplication.recordPermission = .undetermined
        var sceneActive = true
        var micRequests = 0
        var micEntered = Signal()
        var micGate = Gate<Bool>()

        let controller = GlowController(
            session: session,
            library: library,
            observer: observer,
            home: nil,
            initialTyping: true,
            recordPermission: { micStatus },
            requestMicPermission: {
                micRequests += 1
                micEntered.fire()
                return await micGate.wait()
            },
            cameraAuthorizationStatus: { .denied },
            requestCameraPermission: { false },
            sceneActiveOverride: { sceneActive },
            preferencesFile: self.tempDirectory.appendingPathComponent("glow-ctrl-prefs.json"),
            draftRoot: self.tempDirectory.appendingPathComponent("glow-ctrl-drafts", isDirectory: true),
            dismiss: {}
        )
        controller.loadViewIfNeeded()
        controller.started = true
        controller.glowing = true
        controller.typing = true

        // 1. Deferred granted mic switches to voice upon reactivation; deactivation while requesting does not end Glow.
        controller.type(false)
        await micEntered.wait()
        XCTAssertEqual(micRequests, 1)
        XCTAssertTrue(controller.isRequestingPermission)

        sceneActive = false
        controller.handleSceneWillDeactivate()
        XCTAssertFalse(controller.isFinished)

        micStatus = .granted
        micGate.resume(returning: true)
        await self.waitUntil("mic permission request completes") { !controller.isRequestingPermission }
        XCTAssertTrue(controller.typing, "must remain typing until scene reactivates")

        sceneActive = true
        controller.handleSceneDidActivate()
        XCTAssertFalse(controller.typing)

        // 2. type(true) cancels a queued pendingPermissionAction before reactivation.
        controller.type(true)
        XCTAssertTrue(controller.typing)
        micStatus = .undetermined
        micEntered = Signal()
        micGate = Gate<Bool>()
        controller.type(false)
        await micEntered.wait()
        sceneActive = false
        micStatus = .granted
        micGate.resume(returning: true)
        await self.waitUntil("second mic request completes") { !controller.isRequestingPermission }
        controller.type(true)
        sceneActive = true
        controller.handleSceneDidActivate()
        XCTAssertTrue(controller.typing, "type(true) must cancel deferred switch to voice")

        // 3. Denied mic stays in typing mode upon reactivation.
        micStatus = .undetermined
        micEntered = Signal()
        micGate = Gate<Bool>()
        controller.type(false)
        await micEntered.wait()
        sceneActive = false
        micStatus = .denied
        micGate.resume(returning: false)
        await self.waitUntil("denied mic request completes") { !controller.isRequestingPermission }
        sceneActive = true
        controller.handleSceneDidActivate()
        XCTAssertTrue(controller.typing, "denied mic must stay in typing mode")

        // 4. Deactivation when NOT requesting permission ends Glow immediately.
        controller.handleSceneWillDeactivate()
        XCTAssertTrue(controller.isFinished)
    }

    @MainActor
    func testGlowControllerReopenCameraDefersWhileInactiveAndMidRequestFlipPromptsMic() async throws {
        let isolationRoot = self.tempDirectory.appendingPathComponent("glow-flip-iso", isDirectory: true)
        try FileManager.default.createDirectory(at: isolationRoot, withIntermediateDirectories: true)
        let observer = self.makeObserverManager(name: "glow-flip-obs")
        let session = self.makeGlowSession(name: "glow-flip", isolationRoot: isolationRoot)
        let library = GlowLibrary(cache: GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-flip-cache", isDirectory: true)))

        var micRequests = 0
        let cameraEntered = Signal()
        let cameraGate = Gate<Bool>()

        let controller = GlowController(
            session: session,
            library: library,
            observer: observer,
            home: nil,
            initialTyping: true,
            recordPermission: { .undetermined },
            requestMicPermission: {
                micRequests += 1
                return true
            },
            cameraAuthorizationStatus: { .notDetermined },
            requestCameraPermission: {
                cameraEntered.fire()
                return await cameraGate.wait()
            },
            sceneActiveOverride: { true },
            dismiss: {}
        )
        controller.loadViewIfNeeded()
        controller.settings.bubbleMuted = false

        controller.request()
        await cameraEntered.wait()
        XCTAssertEqual(micRequests, 0, "keyboard start must skip mic prompt before camera prompt")

        controller.applyRequestedMode(typing: false)
        cameraGate.resume(returning: true)

        await self.waitUntil("request finishes after mid-request flip") { !controller.isRequestingPermission }
        XCTAssertEqual(micRequests, 1, "flipping to voice mid-request must prompt for undetermined mic permission")
        controller.end()

        // Deferred reopenCamera while scene is inactive executes on reactivation.
        let priorPreferences = GlowPreferences.load()
        defer { _ = priorPreferences.save() }
        var camStatus: AVAuthorizationStatus = .notDetermined
        var sceneActive = true
        let reopenEntered = Signal()
        let reopenGate = Gate<Bool>()
        let camController = GlowController(
            session: session,
            library: library,
            observer: observer,
            home: nil,
            initialTyping: true,
            recordPermission: { .granted },
            requestMicPermission: { true },
            cameraAuthorizationStatus: { camStatus },
            requestCameraPermission: {
                reopenEntered.fire()
                return await reopenGate.wait()
            },
            sceneActiveOverride: { sceneActive },
            preferencesFile: self.tempDirectory.appendingPathComponent("glow-cam-prefs.json"),
            draftRoot: self.tempDirectory.appendingPathComponent("glow-cam-drafts", isDirectory: true),
            dismiss: {}
        )
        camController.loadViewIfNeeded()
        camController.started = true
        camController.glowing = true
        camController.settings.bubbleMuted = true

        camController.reopenCamera()
        await reopenEntered.wait()
        sceneActive = false
        camStatus = .authorized
        reopenGate.resume(returning: true)
        await self.waitUntil("camera reopen request completes") { !camController.isRequestingPermission }
        XCTAssertTrue(camController.settings.bubbleMuted, "must defer unmuting camera until scene reactivates")
        sceneActive = true
        camController.handleSceneDidActivate()
        XCTAssertFalse(camController.settings.bubbleMuted)
        camController.end()
    }

    @MainActor
    func testGlowCoverHostDrainsFreshStateAfterDeferredDismiss() async throws {
        let pairing = self.makePairing()
        let (config, store) = try self.makeConfirmedConfig(pairing: pairing, confirmed: true)
        let owner = try XCTUnwrap(GlowOwner(snapshot: store.snapshot()))
        let cache = GlowCache(directory: self.tempDirectory.appendingPathComponent("glow-host-cache", isDirectory: true))
        _ = try await cache.admit(owner, supported: true, now: Date())
        let isolationRoot = self.tempDirectory.appendingPathComponent("glow-host-iso", isDirectory: true)
        try FileManager.default.createDirectory(at: isolationRoot, withIntermediateDirectories: true)
        config.glowSession = self.makeGlowSession(name: "glow-host", isolationRoot: isolationRoot)
        let library = GlowLibrary(cache: cache)
        _ = await library.preloadCached(config: config)
        config.glow = library

        let observer = self.makeObserverManager(name: "glow-host-obs")
        let pending = PendingGlowOpenState()
        let model = GlowCoverHostTestModel()
        let testStage = GlowStage(
            makeTransport: { _, scope, _, read in
                GlowTestNoOpStageTransport(scope: scope, read: read)
            },
            readyPollInterval: .milliseconds(1),
            snapshotPollInterval: .milliseconds(1),
            deliveryInterval: .zero,
            deadlineTimeout: .seconds(5)
        )
        let curtain = GlowCurtainCoordinator(
            stage: testStage,
            loadPreferences: { GlowPreferences() },
            sceneRewarmDebounce: .zero,
            waitForCommit: {}
        )
        let host = UIHostingController(
            rootView: GlowCoverHostTestWrapper(model: model, curtain: curtain)
                .environment(config)
                .environment(observer)
                .environment(pending)
                .environment(\.scenePhase, .active)
        )
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let priorKeyWindow = windowScene?.windows.first(where: \.isKeyWindow)
        let window: UIWindow = if let windowScene {
            UIWindow(windowScene: windowScene)
        } else {
            UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 568))
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            priorKeyWindow?.makeKeyAndVisible()
        }

        pending.enqueue(mode: .keyboard)
        await self.waitUntil("GlowCoverHost calls dismissBlockingPresentations once") {
            model.dismissCalls >= 1
        }
        await self.waitUntil("GlowCoverHost drains fresh snapshot and drops on pairingBlocked") {
            pending.request == nil
        }
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(model.dismissCalls, 1, "GlowCoverHost must not loop on stale hasBlockingPresentation == true")
        XCTAssertFalse(pending.isCoverPresented)
    }
}
