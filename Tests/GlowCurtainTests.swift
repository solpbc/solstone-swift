// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import Foundation
import Observation
import SolstoneSPL
import SwiftUI
import UIKit
import XCTest

@MainActor
final class GlowTestNoOpStageTransport: GlowStageTransport {
    var onClosed: (@MainActor () -> Void)?
    private let scope: TileScope
    private let read: @MainActor (TileScope, [String: Any]) async throws -> [String: Any]
    private var view: UIView?

    init(
        scope: TileScope,
        read: @escaping @MainActor (TileScope, [String: Any]) async throws -> [String: Any]
    ) {
        self.scope = scope
        self.read = read
    }

    func open(frame: CGRect) async throws -> UIView {
        let surface = UIView(frame: frame)
        self.view = surface
        _ = try? await self.read(self.scope, ["type": "glow.ready", "id": "stars", "v": 1, "proto": "solstone.glow"])
        return surface
    }

    func send(_ payload: [String: Any]) async throws {}

    func isRendered(dark: Bool) async throws -> Bool { true }

    func close() {
        self.view?.removeFromSuperview()
        self.view = nil
    }
}

@MainActor
private final class FakeGlowStageTransport: GlowStageTransport {
    let instanceID = UUID()
    var onClosed: (@MainActor () -> Void)?
    private let scope: TileScope
    private let read: @MainActor (TileScope, [String: Any]) async throws -> [String: Any]
    private var surface: UIView?
    var autoReadyScene: GlowScene? = .stars
    var renderedDark: Bool?
    var failSendOnIndex: Int?
    private(set) var openFrames: [CGRect] = []
    private(set) var sentPayloads: [[String: Any]] = []
    private(set) var closeCount = 0
    var onCloseEvent: (() -> Void)?
    var isRenderedHandler: (@MainActor (Bool) async throws -> Bool)?

    init(
        scope: TileScope,
        read: @escaping @MainActor (TileScope, [String: Any]) async throws -> [String: Any]
    ) {
        self.scope = scope
        self.read = read
    }

    var sentTypes: [String] {
        self.sentPayloads.compactMap { $0["type"] as? String }
    }

    func sentStates() -> [[String: Any]] {
        self.sentPayloads.filter { ($0["type"] as? String) == "glow.state" }
    }

    func sentLifecycles() -> [String] {
        self.sentPayloads
            .filter { ($0["type"] as? String) == "glow.lifecycle" }
            .compactMap { $0["phase"] as? String }
    }

    func sentDictionaries() -> [[String]] {
        self.sentPayloads
            .filter { ($0["type"] as? String) == "glow.dictionary" }
            .compactMap { $0["words"] as? [String] }
    }

    func open(frame: CGRect) async throws -> UIView {
        self.openFrames.append(frame)
        let view = UIView(frame: frame)
        self.surface = view
        if let scene = self.autoReadyScene {
            _ = try await self.read(self.scope, [
                "type": "glow.ready",
                "id": scene.rawValue,
                "v": 1,
                "proto": "solstone.glow",
            ])
        }
        return view
    }

    func emitReady(scene: GlowScene) async throws {
        _ = try await self.read(self.scope, [
            "type": "glow.ready",
            "id": scene.rawValue,
            "v": 1,
            "proto": "solstone.glow",
        ])
    }

    func send(_ payload: [String: Any]) async throws {
        let index = self.sentPayloads.count
        if self.failSendOnIndex == index {
            self.failSendOnIndex = nil
            throw TileHostError.notReady
        }
        self.sentPayloads.append(payload)
        if (payload["type"] as? String) == "glow.state", let mode = payload["mode"] as? String {
            self.renderedDark = (mode == "typing")
        }
    }

    func isRendered(dark: Bool) async throws -> Bool {
        if let handler = self.isRenderedHandler {
            return try await handler(dark)
        }
        guard let renderedDark = self.renderedDark else { return true }
        return renderedDark == dark
    }

    func close() {
        self.closeCount += 1
        self.surface?.removeFromSuperview()
        self.surface = nil
        self.onCloseEvent?()
    }

    func simulateCrash() {
        self.onClosed?()
    }
}

@MainActor
@Observable
private final class GlowPullDownHostModel {
    var hasBlockingPresentation = true
}

@MainActor
private struct GlowPullDownHostView: View {
    let model: GlowPullDownHostModel
    let curtain: GlowCurtainCoordinator
    var body: some View {
        Color.clear.modifier(GlowCoverHost(
            isKeyScene: true,
            pairingBlocked: false,
            hasBlockingPresentation: self.model.hasBlockingPresentation,
            dismissBlockingPresentations: {},
            dismissShelfIfOpen: {},
            curtain: self.curtain
        ))
    }
}

nonisolated final class GlowCurtainTests: XCTestCase {
    private func makeScratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-curtain-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeBundle(words: [String] = []) throws -> GlowBundle {
        let payload: [String: Any] = [
            "v": 1,
            "words": words,
            "stars": try GlowScene.stars.bundledBytes().base64EncodedString(),
            "garden": try GlowScene.garden.bundledBytes().base64EncodedString(),
        ]
        return try GlowBundle(bytes: JSONSerialization.data(withJSONObject: payload))
    }

    /// The settings page as it saves an edit: what the owner changed there, over what is on disk now.
    @MainActor
    private func page(_ base: GlowPreferences, on file: URL, edit: (inout GlowPreferences) -> Void) {
        var edited = base
        edit(&edited)
        XCTAssertTrue(GlowPreferences.applying(changesFrom: base, to: edited, over: .load(from: file)).save(to: file))
    }

    @MainActor
    func testTheSettingsPageKeepsACameraShutInAGlow() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("glow-prefs-\(UUID().uuidString).json")
        self.addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let opened = GlowPreferences()
        XCTAssertFalse(opened.bubbleMuted)
        var shut = opened
        shut.bubbleMuted = true
        XCTAssertTrue(shut.save(to: file))

        self.page(opened, on: file) { $0.scene = .garden }
        XCTAssertEqual(GlowPreferences.load(from: file).scene, .garden)
        XCTAssertTrue(GlowPreferences.load(from: file).bubbleMuted)

        // Picking a camera there is a choice to turn it on.
        self.page(opened, on: file) { $0.cameraLayout = .rear }
        XCTAssertFalse(GlowPreferences.load(from: file).bubbleMuted)
        XCTAssertEqual(GlowPreferences.load(from: file).cameras, .rear)
    }

    @MainActor
    func testAnOpenGlowKeepsACameraShutOnTheSettingsPage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glow-shut-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let (session, observer) = try self.makeSessionAndObserver(root: root)
        let file = root.appendingPathComponent("prefs.json")
        let opened = GlowPreferences()
        XCTAssertTrue(opened.save(to: file))
        let glow = GlowController(
            session: session,
            library: GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true))),
            observer: observer,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: GlowStage(makeTransport: { _, scope, _, read in FakeGlowStageTransport(scope: scope, read: read) }),
            preferencesFile: file,
            draftRoot: root.appendingPathComponent("draft", isDirectory: true)
        )
        glow.enterActiveForTesting()

        self.page(opened, on: file) { $0.bubbleMuted = true }
        for place in [CGPoint(x: 0.25, y: 0.25), CGPoint(x: 0.75, y: 0.5)] {
            glow.settings.location = place
            glow.save()
            XCTAssertTrue(GlowPreferences.load(from: file).bubbleMuted)
            XCTAssertEqual(GlowPreferences.load(from: file).location, place)
        }
        glow.type(true)
        XCTAssertEqual(GlowPreferences.load(from: file).lastMode, .keyboard)
        XCTAssertTrue(GlowPreferences.load(from: file).bubbleMuted)
        glow.end(reason: .dismantle)
        await session.waitForFinish()
        XCTAssertTrue(GlowPreferences.load(from: file).bubbleMuted)
    }

    @MainActor
    private func makeSessionAndObserver(root: URL) throws -> (GlowSession, ObserverManager) {
        let isolationRoot = root.appendingPathComponent("iso", isDirectory: true)
        try FileManager.default.createDirectory(at: isolationRoot, withIntermediateDirectories: true)
        let suiteName = "glow-curtain-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        self.addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let clock = MockObserverClock()
        let uploader = MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: root.appendingPathComponent("obs", isDirectory: true)),
            clock: clock
        )
        let observer = ObserverManager(
            recorder: MockObserverRecorder(),
            mobileSegmentEngine: MobileSegmentEngine(uploader: uploader, clock: clock),
            journalEvents: uploader.journalEvents,
            clock: clock,
            liveActivity: MockObserverLiveActivity(),
            defaults: defaults
        )
        let mirror = TransferStatusMirror()
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: root.appendingPathComponent("spool", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline")),
            statusMirror: mirror,
            maxConcurrent: 1,
            glowCapability: { _ in false }
        )
        let session = GlowSession(
            engine: engine,
            mirror: mirror,
            draftRoot: root.appendingPathComponent("drafts", isDirectory: true),
            isolationRoot: isolationRoot
        )
        return (session, observer)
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
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private func makeKeyWindow() -> (UIWindow, UIWindow?) {
        let windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let priorKeyWindow = windowScene?.windows.first(where: \.isKeyWindow)
        let window: UIWindow = if let windowScene {
            UIWindow(windowScene: windowScene)
        } else {
            UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        }
        return (window, priorKeyWindow)
    }

    @MainActor
    private func hostInFreshWindow(_ controller: UIViewController) async -> @MainActor () -> Void {
        let (window, priorKeyWindow) = self.makeKeyWindow()
        if let scene = window.windowScene {
            await self.waitUntil("window scene foreground active") { scene.activationState == .foregroundActive }
        }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return {
            window.isHidden = true
            window.rootViewController = nil
            priorKeyWindow?.makeKeyAndVisible()
        }
    }

    // MARK: - AC1: Curtain math & thresholds

    func testCurtainMathDeadzoneThresholdsAndEdgeCases() {
        XCTAssertEqual(GlowCurtainMath.peekOffset(translationY: -10, containerHeight: 800), 0)
        XCTAssertEqual(GlowCurtainMath.peekOffset(translationY: 0, containerHeight: 800), 0)
        XCTAssertEqual(GlowCurtainMath.peekOffset(translationY: 6, containerHeight: 800), 0)
        XCTAssertEqual(GlowCurtainMath.peekOffset(translationY: 16, containerHeight: 800), 10)
        XCTAssertEqual(GlowCurtainMath.peekOffset(translationY: 1200, containerHeight: 800), 800)
        XCTAssertEqual(GlowCurtainMath.peekOffset(translationY: .nan, containerHeight: 800), 0)
        XCTAssertEqual(GlowCurtainMath.peekOffset(translationY: 50, containerHeight: 0), 0)

        XCTAssertTrue(GlowCurtainMath.isAtTop(contentOffsetY: -112, adjustedTopInset: 112))
        XCTAssertTrue(GlowCurtainMath.isAtTop(contentOffsetY: -110.0, adjustedTopInset: 112))
        XCTAssertFalse(GlowCurtainMath.isAtTop(contentOffsetY: -109.9, adjustedTopInset: 112))
        XCTAssertEqual(GlowCurtainMath.pinnedContentOffsetY(adjustedTopInset: 112), -112)

        XCTAssertFalse(GlowCurtainMath.shouldCommitOpen(offset: 75.9, velocity: 419.9))
        XCTAssertTrue(GlowCurtainMath.shouldCommitOpen(offset: 76, velocity: 0))
        XCTAssertTrue(GlowCurtainMath.shouldCommitOpen(offset: 10, velocity: 420))

        XCTAssertFalse(GlowCurtainMath.shouldCommitDismiss(progress: 0.75, velocity: -420, cancelled: false))
        XCTAssertTrue(GlowCurtainMath.shouldCommitDismiss(progress: 0.749, velocity: 0, cancelled: false))
        XCTAssertTrue(GlowCurtainMath.shouldCommitDismiss(progress: 0.95, velocity: -421, cancelled: false))
        XCTAssertFalse(GlowCurtainMath.shouldCommitDismiss(progress: 0.1, velocity: -900, cancelled: true))

        let allReasons: [(GlowDismissReason, Bool)] = [
            (.interactive, false),
            (.command, false),
            (.acquireFailed, false),
            (.interrupted, false),
            (.deactivated, true),
            (.backgrounded, true),
            (.failure, true),
            (.dismantle, true),
            (.unlinked, true),
        ]
        for (reason, immediateWithoutCrossFade) in allReasons {
            XCTAssertEqual(
                GlowCurtainMath.shouldDismissImmediately(reason: reason, usesCrossFade: false),
                immediateWithoutCrossFade,
                "reason=\(reason) crossFade=false"
            )
            XCTAssertTrue(
                GlowCurtainMath.shouldDismissImmediately(reason: reason, usesCrossFade: true),
                "reason=\(reason) crossFade=true"
            )
        }

        XCTAssertEqual(GlowCurtainMath.springInitialVelocity(pointsPerSecond: 600, distance: 300), 2, accuracy: 0.001)
        let zeroDistance = GlowCurtainMath.springInitialVelocity(pointsPerSecond: 400, distance: 0)
        XCTAssertTrue(zeroDistance.isFinite)
        XCTAssertEqual(zeroDistance, GlowCurtainMath.maxSpringInitialVelocity)
        XCTAssertEqual(GlowCurtainMath.springInitialVelocity(pointsPerSecond: -100, distance: 300), 0)
        XCTAssertEqual(GlowCurtainMath.springInitialVelocity(pointsPerSecond: 10_000, distance: 10), GlowCurtainMath.maxSpringInitialVelocity)
        XCTAssertEqual(GlowCurtainMath.springInitialVelocity(pointsPerSecond: .nan, distance: 100), 0)

        XCTAssertFalse(GlowCurtainMath.showsNightGround(typing: false, permission: .granted, micFailed: false))
        XCTAssertTrue(GlowCurtainMath.showsNightGround(typing: true, permission: .granted, micFailed: false))
        XCTAssertTrue(GlowCurtainMath.showsNightGround(typing: false, permission: .denied, micFailed: false))
        XCTAssertTrue(GlowCurtainMath.showsNightGround(typing: false, permission: .undetermined, micFailed: false))
        XCTAssertTrue(GlowCurtainMath.showsNightGround(typing: false, permission: .granted, micFailed: true))

        XCTAssertFalse(GlowCurtainMath.shouldShowMutedPeekPill(bubbleMuted: false, cameraStatus: .authorized))
        XCTAssertFalse(GlowCurtainMath.shouldShowMutedPeekPill(bubbleMuted: false, cameraStatus: .notDetermined))
        XCTAssertTrue(GlowCurtainMath.shouldShowMutedPeekPill(bubbleMuted: true, cameraStatus: .authorized))
        XCTAssertTrue(GlowCurtainMath.shouldShowMutedPeekPill(bubbleMuted: false, cameraStatus: .denied))
        XCTAssertTrue(GlowCurtainMath.shouldShowMutedPeekPill(bubbleMuted: false, cameraStatus: .restricted))
    }

    // MARK: - AC2: GlowStage pre-warm, dictionary deferral, retry & hideUntilRendered

    @MainActor
    func testGlowStageDefersDictionaryQueuesBeforeReadyPreservesOnRetryAndClearsOnCloseOrShow() async throws {
        var transports: [FakeGlowStageTransport] = []
        var nextAutoReady: GlowScene? = .stars
        var failNextFirstSend = false

        let stage = GlowStage(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = nextAutoReady
                if failNextFirstSend {
                    t.failSendOnIndex = 0
                    failNextFirstSend = false
                }
                transports.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero,
            deadlineTimeout: .seconds(5)
        )

        var visibleCount = 0
        var coverCount = 0
        stage.onVisible = { visibleCount += 1 }
        stage.onCover = { coverCount += 1 }

        let bundle = try self.makeBundle(words: ["cedar", "river"])
        stage.show(.stars, bundle: bundle)
        await self.waitUntil("first mount visible") { stage.isVisible }

        let first = try XCTUnwrap(transports.first)
        XCTAssertEqual(first.sentLifecycles(), ["quiesced"])
        XCTAssertTrue(first.sentDictionaries().isEmpty, "show() must never emit glow.dictionary before sendDictionary()")
        XCTAssertEqual(stage.currentPhase, .quiesced)

        // Empty dictionary is ignored.
        stage.sendDictionary([])
        try? await Task.sleep(for: .milliseconds(15))
        XCTAssertTrue(first.sentDictionaries().isEmpty)

        // Serial ordering after ready: state -> dictionary -> lifecycle(active).
        stage.send(.state(typing: false, pill: nil, safe: .zero, keyboard: 0, voice: 1, keys: 0.35, reduced: false))
        stage.sendDictionary(["cedar", "river"])
        stage.send(.lifecycle(.active))
        await self.waitUntil("active lifecycle delivered") { first.sentLifecycles().last == "active" }
        XCTAssertEqual(first.sentDictionaries(), [["cedar", "river"]])
        let stateIdx = try XCTUnwrap(first.sentTypes.lastIndex(of: "glow.state"))
        let dictIdx = try XCTUnwrap(first.sentTypes.lastIndex(of: "glow.dictionary"))
        let phaseIdx = try XCTUnwrap(first.sentTypes.lastIndex(of: "glow.lifecycle"))
        XCTAssertLessThan(stateIdx, dictIdx)
        XCTAssertLessThan(dictIdx, phaseIdx)

        // hideUntilRendered covers immediately and re-fires onVisible once opposite mode renders.
        let coversBefore = coverCount
        let visiblesBefore = visibleCount
        stage.hideUntilRendered()
        XCTAssertFalse(stage.isVisible)
        XCTAssertEqual(coverCount, coversBefore + 1)
        stage.send(.state(typing: true, pill: nil, safe: .zero, keyboard: 0, voice: 1, keys: 0.35, reduced: false))
        await self.waitUntil("re-verified visible in typing mode") { visibleCount == visiblesBefore + 1 }
        XCTAssertTrue(stage.isVisible)
        XCTAssertTrue(stage.currentDark)

        // Subsequent show() clears prior authorized words.
        stage.show(.stars, bundle: bundle)
        await self.waitUntil("second show visible") { transports.count == 2 && stage.isVisible }
        XCTAssertTrue(transports[1].sentDictionaries().isEmpty)

        // sendDictionary() before glow.ready queues and delivers on ready, and survives a single-retry remount.
        nextAutoReady = nil
        failNextFirstSend = true
        stage.close()
        XCTAssertEqual(stage.currentPhase, .quiesced)
        stage.show(.stars, bundle: bundle)
        await self.waitUntil("third transport opened") { transports.count == 3 && !transports[2].openFrames.isEmpty }
        stage.sendDictionary(["meadow"])
        XCTAssertTrue(transports[2].sentDictionaries().isEmpty)
        nextAutoReady = .stars
        try await transports[2].emitReady(scene: .stars)
        await self.waitUntil("retry transport receives queued dictionary and renders") {
            transports.count == 4 && stage.isVisible
        }
        XCTAssertEqual(transports[3].sentDictionaries(), [["meadow"]])

        // close() clears authorized words so the next show() does not re-emit them.
        stage.close()
        stage.show(.stars, bundle: bundle)
        await self.waitUntil("post-close show visible") { transports.count == 5 && stage.isVisible }
        XCTAssertTrue(transports[4].sentDictionaries().isEmpty)
    }

    @MainActor
    func testGlowStagePolarityFlipMidSnapshotRejectsStaleFrameAndResetsBudget() async throws {
        var transports: [FakeGlowStageTransport] = []
        var lightCalls = 0
        var darkCalls = 0
        var staleGate: CheckedContinuation<Bool, Never>?

        weak var stageRef: GlowStage?
        let stage = GlowStage(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = .stars
                t.isRenderedHandler = { dark in
                    if !dark {
                        lightCalls += 1
                        if lightCalls < 35 {
                            return false
                        }
                        if lightCalls == 35 {
                            return await withCheckedContinuation { staleGate = $0 }
                        }
                        return true
                    } else {
                        darkCalls += 1
                        // 35 light attempts + 10 dark failures = 45 > 40; must still succeed because budget resets.
                        if darkCalls <= 10 {
                            XCTAssertFalse(stageRef?.isVisible ?? true)
                            return false
                        }
                        return true
                    }
                }
                transports.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero,
            deadlineTimeout: .seconds(5)
        )
        stageRef = stage

        var visibleCount = 0
        stage.onVisible = { visibleCount += 1 }
        stage.send(.state(typing: false, pill: nil, safe: .zero, keyboard: 0, voice: 1, keys: 0.35, reduced: false))

        let bundle = try self.makeBundle()
        stage.show(.stars, bundle: bundle)

        await self.waitUntil("light snapshot suspended on attempt 35") { staleGate != nil }
        XCTAssertFalse(stage.isVisible)
        XCTAssertEqual(visibleCount, 0)

        // Flip polarity to night while the light snapshot is in flight, then resolve the stale snapshot as rendered.
        stage.send(.state(typing: true, pill: nil, safe: .zero, keyboard: 0, voice: 1, keys: 0.35, reduced: false))
        staleGate?.resume(returning: true)
        staleGate = nil

        await self.waitUntil("dark verification starts") { darkCalls >= 1 }
        XCTAssertEqual(visibleCount, 0, "stale light snapshot must not trigger onVisible after polarity flip")
        XCTAssertFalse(stage.isVisible)

        await self.waitUntil("dark polarity eventually renders after reset budget") { stage.isVisible }
        XCTAssertEqual(visibleCount, 1)
        XCTAssertTrue(stage.currentDark)
        XCTAssertGreaterThanOrEqual(darkCalls, 11)
        XCTAssertEqual(transports.count, 1, "polarity flip must reset verification budget without remounting")
    }

    @MainActor
    func testGlowStageVerificationDoesNotStarveUnderVoiceAndPointerTraffic() async throws {
        var transports: [FakeGlowStageTransport] = []
        var snapshotCalls = 0
        var snapshotGate: CheckedContinuation<Bool, Never>?

        let stage = GlowStage(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = .stars
                t.isRenderedHandler = { _ in
                    snapshotCalls += 1
                    if snapshotCalls == 1 {
                        return await withCheckedContinuation { snapshotGate = $0 }
                    }
                    return true
                }
                transports.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .milliseconds(25),
            deadlineTimeout: .seconds(5)
        )

        var visibleCount = 0
        stage.onVisible = { visibleCount += 1 }
        stage.send(.state(typing: false, pill: nil, safe: .zero, keyboard: 0, voice: 1, keys: 0.35, reduced: false))
        stage.show(.stars, bundle: try self.makeBundle())

        await self.waitUntil("first snapshot suspended") { snapshotGate != nil }
        // Queue unrelated voice and pointer signals so drain() stays active across snapshot completion.
        stage.send(.voice(0.6))
        stage.send(.pointer(CGPoint(x: 120, y: 200), active: true, tap: false, touch: true))
        let traffic = Task { @MainActor in
            for step in 0..<6 {
                stage.send(.voice(Float(step) * 0.1))
                stage.send(.pointer(CGPoint(x: 120 + step, y: 200), active: true, tap: false, touch: true))
                try? await Task.sleep(for: .milliseconds(4))
            }
        }
        snapshotGate?.resume(returning: true)
        snapshotGate = nil

        await self.waitUntil("stage becomes visible without waiting on voice/pointer delivery") { stage.isVisible }
        traffic.cancel()
        XCTAssertEqual(snapshotCalls, 1, "unrelated voice/pointer delivery must not discard an in-flight snapshot")
        XCTAssertEqual(visibleCount, 1)
        XCTAssertEqual(transports.count, 1)
    }

    // MARK: - AC3: Coordinator pre-warm, crash-loop guard, opposite-mode cover, debounce, ordering & recycle

    @MainActor
    func testCoordinatorPrewarmLifecycleDebounceCrashGuardAndDismissOrdering() async throws {
        var transports: [FakeGlowStageTransport] = []
        var expectedScene: GlowScene = .stars
        var events: [String] = []
        let stage = GlowStage(
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = expectedScene
                t.onCloseEvent = { events.append("stage.close:\(t.instanceID)") }
                transports.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero,
            deadlineTimeout: .seconds(5)
        )

        var prefs = GlowPreferences()
        prefs.scene = .stars
        var commitCalled = 0
        var commitContinuation: CheckedContinuation<Void, Never>?
        var holdCommit = false

        let coordinator = GlowCurtainCoordinator(
            stage: stage,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .authorized },
            loadPreferences: { prefs },
            reducedMotionProvider: { false },
            sceneRewarmDebounce: .milliseconds(60),
            openFallbackDelay: .milliseconds(40),
            dismissFallbackDelay: .milliseconds(40),
            waitForCommit: {
                commitCalled += 1
                events.append("waitForCommit")
                if holdCommit {
                    await withCheckedContinuation { commitContinuation = $0 }
                }
            }
        )

        let bundle = try self.makeBundle(words: ["private"])
        let rev1 = UUID()
        let baseEnv = GlowCurtainEnvironment(
            isGlowReady: true,
            isSceneActive: true,
            isBackground: false,
            isKeyScene: true,
            isShelfOpen: false,
            hasBlockingPresentation: false,
            bundle: bundle,
            revision: rev1,
            containerMetrics: GlowContainerMetrics(width: 390, height: 844),
            isForegroundActiveForCommit: true
        )

        // Does not pre-warm when not key, zero size, shelf open, or blocking presentation.
        var blocked = baseEnv
        blocked.isKeyScene = false
        coordinator.syncEnvironment(blocked)
        XCTAssertTrue(transports.isEmpty)

        blocked = baseEnv
        blocked.containerMetrics = .zero
        coordinator.syncEnvironment(blocked)
        XCTAssertTrue(transports.isEmpty)

        blocked = baseEnv
        blocked.isShelfOpen = true
        coordinator.syncEnvironment(blocked)
        XCTAssertTrue(transports.isEmpty)

        blocked = baseEnv
        blocked.hasBlockingPresentation = true
        coordinator.syncEnvironment(blocked)
        XCTAssertTrue(transports.isEmpty)

        // Pre-warms once when eligible.
        coordinator.syncEnvironment(baseEnv)
        await self.waitUntil("initial pre-warm visible") { coordinator.stageVisible }
        XCTAssertEqual(transports.count, 1)
        XCTAssertEqual(transports[0].sentLifecycles(), ["quiesced"])
        XCTAssertTrue(transports[0].sentDictionaries().isEmpty)
        XCTAssertNil(GlowController.current)

        // Sensitivity-only preference change emits zero redundant glow.state payloads.
        let stateCountBefore = transports[0].sentStates().count
        prefs.voiceSensitivity = 5.5
        coordinator.handlePreferencesChanged()
        try? await Task.sleep(for: .milliseconds(15))
        XCTAssertEqual(transports[0].sentStates().count, stateCountBefore)

        // Peek stays quiesced with zero dictionary.
        coordinator.beginPeek(mode: .voice)
        coordinator.updatePeek(offset: 40)
        XCTAssertEqual(coordinator.phase, .peeking)
        XCTAssertEqual(stage.currentPhase, .quiesced)
        XCTAssertTrue(transports[0].sentDictionaries().isEmpty)
        XCTAssertNil(GlowController.current)
        coordinator.cancelPeek(usesCrossFade: true)
        XCTAssertEqual(coordinator.phase, .closed)
        XCTAssertEqual(coordinator.offset, 0)

        // Idle crash does not respawn for the same (scene, revision).
        transports[0].simulateCrash()
        XCTAssertEqual(transports[0].closeCount, 1)
        XCTAssertFalse(coordinator.stageVisible)
        coordinator.syncEnvironment(baseEnv)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(transports.count, 1, "idle crash must not crash-loop for the same scene/revision")

        // Cycling background clears the crash-loop guard and allows warming on return.
        var bg = baseEnv
        bg.isBackground = true
        bg.isSceneActive = false
        coordinator.syncEnvironment(bg)
        coordinator.syncEnvironment(baseEnv)
        await self.waitUntil("re-warmed after background cycle") { transports.count == 2 && coordinator.stageVisible }

        // Scene change while shelf is open closes immediately and defers re-warm until shelf closes.
        var shelfOpen = baseEnv
        shelfOpen.isShelfOpen = true
        coordinator.syncEnvironment(shelfOpen)
        prefs.scene = .garden
        expectedScene = .garden
        coordinator.handlePreferencesChanged()
        XCTAssertEqual(transports[1].closeCount, 1)
        try? await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(transports.count, 2, "must defer re-warm while shelf is open")

        // Closing shelf warms garden once.
        coordinator.syncEnvironment(baseEnv)
        await self.waitUntil("garden warmed after shelf close") { transports.count == 3 && coordinator.stageVisible }

        // Rapid scene toggles while shelf is closed debounce into one spawn.
        prefs.scene = .stars
        expectedScene = .stars
        coordinator.handlePreferencesChanged()
        prefs.scene = .garden
        expectedScene = .garden
        coordinator.handlePreferencesChanged()
        prefs.scene = .stars
        expectedScene = .stars
        coordinator.handlePreferencesChanged()
        XCTAssertEqual(transports[2].closeCount, 1)
        await self.waitUntil("debounced single re-warm to stars") { transports.count == 4 && coordinator.stageVisible }
        XCTAssertEqual(transports.count, 4)

        // Revision change while idle retires immediately.
        var rev2Env = baseEnv
        rev2Env.revision = UUID()
        coordinator.syncEnvironment(rev2Env)
        XCTAssertEqual(transports[3].closeCount, 1)
        await self.waitUntil("rev2 warmed") { transports.count == 5 && coordinator.stageVisible }

        // Opposite-mode commitOpen on day-warmed stage hides stageVisible until night frame renders.
        let warmTransport = transports[4]
        XCTAssertFalse(stage.currentDark)
        let openID = UUID()
        coordinator.commitOpen(id: openID, mode: .keyboard, isShortcut: true, velocity: 0, usesCrossFade: false)
        XCTAssertFalse(coordinator.stageVisible, "opposite-mode commit must cover stale day bitmap immediately")
        XCTAssertTrue(coordinator.showsNightGround)
        await self.waitUntil("night frame rendered") { coordinator.stageVisible }
        await self.waitUntil("curtain cleared") { coordinator.isCurtainCleared }

        // Active-session immunity: revision change and preference change do not close active stage.
        var rev3Env = rev2Env
        rev3Env.revision = UUID()
        coordinator.syncEnvironment(rev3Env)
        prefs.scene = .garden
        expectedScene = .garden
        coordinator.handlePreferencesChanged()
        XCTAssertEqual(warmTransport.closeCount, 0)

        // Normal foreground interactive dismiss: stage.close() runs strictly after offset==0, waitForCommit, markCovered, waitForHidden.
        events.removeAll()
        holdCommit = true
        var hiddenGate: CheckedContinuation<Void, Never>?
        var clearedID: UUID?
        var completed = false
        coordinator.beginDismiss(
            id: openID,
            reason: .interactive,
            velocity: -500,
            usesCrossFade: false,
            markCovered: {
                XCTAssertEqual(coordinator.offset, 0)
                events.append("markCovered")
            },
            waitForHidden: {
                events.append("waitForHidden")
                await withCheckedContinuation { hiddenGate = $0 }
            },
            onClearPresentation: { id in
                clearedID = id
                events.append("clearPresentation")
            },
            onComplete: { _ in
                completed = true
                events.append("complete")
            }
        )
        await self.waitUntil("dismiss reaches waitForCommit") { commitContinuation != nil }
        XCTAssertEqual(warmTransport.closeCount, 0)
        commitContinuation?.resume()
        commitContinuation = nil
        await self.waitUntil("dismiss reaches waitForHidden") { hiddenGate != nil }
        XCTAssertEqual(warmTransport.closeCount, 0)
        hiddenGate?.resume()
        hiddenGate = nil
        await self.waitUntil("dismiss completed") { completed }

        XCTAssertEqual(clearedID, openID)
        XCTAssertEqual(warmTransport.closeCount, 1)
        XCTAssertEqual(events, [
            "waitForCommit",
            "markCovered",
            "waitForHidden",
            "clearPresentation",
            "stage.close:\(warmTransport.instanceID)",
            "complete",
        ])

        // Async recycle creates a fresh distinct transport.
        await self.waitUntil("fresh transport recycled") { transports.count == 6 }
        XCTAssertNotEqual(transports[5].instanceID, warmTransport.instanceID)

        // Foreground usesCrossFade dismiss STILL runs waitForCommit before markCovered.
        holdCommit = false
        let commitsBeforeCrossFade = commitCalled
        let crossID = UUID()
        coordinator.commitOpen(id: crossID, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: true)
        var crossDone = false
        coordinator.beginDismiss(
            id: crossID,
            reason: .command,
            velocity: 0,
            usesCrossFade: true,
            markCovered: {},
            waitForHidden: {},
            onClearPresentation: { _ in },
            onComplete: { _ in crossDone = true }
        )
        await self.waitUntil("cross-fade dismiss done") { crossDone }
        XCTAssertEqual(commitCalled, commitsBeforeCrossFade + 1)

        // Wait for recycle, then test in-flight .dismissing suspended in waitForHidden completes synchronously on background.
        await self.waitUntil("post-crossfade recycle") { transports.count == 7 }
        let bgID = UUID()
        coordinator.commitOpen(id: bgID, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        holdCommit = false
        var bgCovered = false
        var bgCleared = false
        var bgHiddenGate: CheckedContinuation<Void, Never>?
        coordinator.beginDismiss(
            id: bgID,
            reason: .interactive,
            velocity: -300,
            usesCrossFade: false,
            markCovered: { bgCovered = true },
            waitForHidden: {
                await withCheckedContinuation { bgHiddenGate = $0 }
            },
            onClearPresentation: { _ in bgCleared = true },
            onComplete: { _ in }
        )
        await self.waitUntil("bg dismiss reaches waitForHidden") { bgHiddenGate != nil }
        XCTAssertTrue(bgCovered)
        XCTAssertFalse(bgCleared)
        XCTAssertEqual(transports[6].closeCount, 0)
        var bgNow = rev3Env
        bgNow.isBackground = true
        bgNow.isSceneActive = false
        coordinator.syncEnvironment(bgNow)
        XCTAssertEqual(coordinator.phase, .closed)
        XCTAssertEqual(coordinator.offset, 0)
        XCTAssertTrue(bgCovered)
        XCTAssertTrue(bgCleared)
        XCTAssertNil(coordinator.activePresentation)
        XCTAssertEqual(transports[6].closeCount, 1)
        bgHiddenGate?.resume()
        bgHiddenGate = nil
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(transports.count, 7, "recycle must not spawn while backgrounded")
    }

    // MARK: - AC4: Startup flash fix

    @MainActor
    func testStartupSkyHonestyAndMicUnavailableFallback() async throws {
        self.addTeardownBlock { UserDefaults.standard.removeObject(forKey: "glow.guide.unpaired") }
        let root = try self.makeScratch()
        let (session, observer) = try self.makeSessionAndObserver(root: root)
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        let bundle = try self.makeBundle()

        func makeStage() -> (GlowStage, () -> FakeGlowStageTransport?) {
            var latest: FakeGlowStageTransport?
            let stage = GlowStage(
                makeTransport: { _, scope, _, read in
                    let t = FakeGlowStageTransport(scope: scope, read: read)
                    latest = t
                    return t
                },
                readyPollInterval: .milliseconds(2),
                snapshotPollInterval: .milliseconds(2),
                deliveryInterval: .zero
            )
            return (stage, { latest })
        }

        // 1. Granted voice launch emits "voice" immediately while voiceRunning == false.
        let (stage1, getT1) = makeStage()
        stage1.show(.stars, bundle: bundle)
        await self.waitUntil("stage1 visible") { stage1.isVisible }
        let t1 = try XCTUnwrap(getT1())

        var micPerm: AVAudioApplication.recordPermission = .granted
        let prefsFile = root.appendingPathComponent("prefs1.json")
        let ctrl1 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { micPerm },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage1,
            preferencesFile: prefsFile,
            draftRoot: root.appendingPathComponent("d1", isDirectory: true),
            isCurtainCleared: true
        )
        ctrl1.enterActiveForTesting()
        await self.waitUntil("voice state sent") {
            t1.sentStates().last?["mode"] as? String == "voice"
        }
        XCTAssertFalse(ctrl1.typing)

        // handleMicrophoneUnavailable sets micFailed and flips to "typing".
        ctrl1.handleMicrophoneUnavailable(.unavailable)
        await self.waitUntil("unavailable flips to typing") {
            t1.sentStates().last?["mode"] as? String == "typing"
        }
        XCTAssertTrue(ctrl1.typing)

        // type(false) when denied stays typing; when granted clears micFailed and immediately emits "voice".
        micPerm = .denied
        ctrl1.type(false)
        XCTAssertTrue(ctrl1.typing)

        micPerm = .granted
        ctrl1.type(false)
        await self.waitUntil("type(false) restores voice immediately") {
            t1.sentStates().last?["mode"] as? String == "voice"
        }
        XCTAssertFalse(ctrl1.typing)
        ctrl1.end(reason: .dismantle)
        await session.waitForFinish()

        // 2. Denied and undetermined mic permission emit "typing" (negative twins).
        for perm in [AVAudioApplication.recordPermission.denied, .undetermined] {
            let (stageN, getTN) = makeStage()
            stageN.show(.stars, bundle: bundle)
            await self.waitUntil("stageN visible") { stageN.isVisible }
            let tn = try XCTUnwrap(getTN())
            let ctrlN = GlowController(
                session: session,
                library: library,
                observer: observer,
                initialTyping: false,
                recordPermission: { perm },
                cameraAuthorizationStatus: { .denied },
                sceneActiveOverride: { true },
                stage: stageN,
                preferencesFile: root.appendingPathComponent("prefs-\(perm.rawValue).json"),
                draftRoot: root.appendingPathComponent("dn-\(perm.rawValue)", isDirectory: true)
            )
            ctrlN.enterActiveForTesting()
            await self.waitUntil("non-granted emits typing") {
                tn.sentStates().last?["mode"] as? String == "typing"
            }
            ctrlN.end(reason: .dismantle)
            await session.waitForFinish()
        }

        // 3. Pre-start typing launch with granted mic emits "typing" before active() runs.
        let (stageT, getTT) = makeStage()
        stageT.show(.stars, bundle: bundle)
        await self.waitUntil("stageT visible") { stageT.isVisible }
        let tt = try XCTUnwrap(getTT())
        let ctrlT = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stageT,
            preferencesFile: root.appendingPathComponent("prefs-t.json"),
            draftRoot: root.appendingPathComponent("dt", isDirectory: true)
        )
        ctrlT.updateStateForTesting()
        await self.waitUntil("pre-start typing emits typing") {
            tt.sentStates().last?["mode"] as? String == "typing"
        }
        ctrlT.end(reason: .dismantle)
    }

    // MARK: - AC5: GlowPreferences.lastMode & persistence

    @MainActor
    func testGlowPreferencesLastModeDecodeFallbackMergeAndPersistenceRules() async throws {
        self.addTeardownBlock { UserDefaults.standard.removeObject(forKey: "glow.guide.unpaired") }
        let root = try self.makeScratch()
        let file = root.appendingPathComponent("glow-controls.json")

        // Default.
        let fresh = GlowPreferences.load(from: file)
        XCTAssertNil(fresh.lastMode)
        XCTAssertEqual(fresh.preferredMode, .voice)

        // Hardcoded pre-change legacy JSON without lastMode.
        let legacyJSON = #"{"scene":"garden","bubbleMuted":true,"cameraLayout":"rear"}"#
        try Data(legacyJSON.utf8).write(to: file)
        let decoded = GlowPreferences.load(from: file)
        XCTAssertNil(decoded.lastMode)
        XCTAssertEqual(decoded.preferredMode, .voice)
        XCTAssertEqual(decoded.scene, .garden)
        XCTAssertTrue(decoded.bubbleMuted)
        XCTAssertEqual(decoded.cameraLayout, .rear)

        // Corrupt JSON fallback.
        try Data("{corrupt".utf8).write(to: file)
        let corrupt = GlowPreferences.load(from: file)
        XCTAssertTrue(corrupt.bubbleMuted)
        XCTAssertNil(corrupt.lastMode)
        XCTAssertEqual(corrupt.preferredMode, .voice)

        // The pick the watch follows. A file that can't be read, as while the device is locked,
        // is not a new pick: the last one still stands.
        let suite = "GlowCurtainTests-picked-\(UUID().uuidString)"
        let picks = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { picks.removePersistentDomain(forName: suite) }
        XCTAssertNil(GlowPreferences.pickedScene(from: file, defaults: picks))
        XCTAssertEqual(GlowPreferences.pickedScene(from: root.appendingPathComponent("none.json"), defaults: picks), .stars)
        try Data(legacyJSON.utf8).write(to: file)
        XCTAssertEqual(GlowPreferences.pickedScene(from: file, defaults: picks), .garden)
        try Data("{corrupt".utf8).write(to: file)
        XCTAssertEqual(GlowPreferences.pickedScene(from: file, defaults: picks), .garden)

        // save(to: nonNil) does not post didChangeNotification.
        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: GlowPreferences.didChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { notifications += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        var saved = GlowPreferences()
        saved.lastMode = .voice
        saved.bubbleWidth = 160
        saved.location = CGPoint(x: 0.25, y: 0.75)
        XCTAssertTrue(saved.save(to: file))
        XCTAssertEqual(notifications, 0)

        // An edit on the settings page keeps the mode, pill width and place an open glow saved since.
        let base = GlowPreferences()
        var edited = base
        edited.scene = .garden
        edited.voiceSensitivity = 4.2
        edited.bubbleMuted.toggle()
        var current = saved
        current.lastMode = .keyboard
        let merged = GlowPreferences.applying(changesFrom: base, to: edited, over: current)
        XCTAssertEqual(merged.scene, .garden)
        XCTAssertEqual(merged.voiceSensitivity, 4.2, accuracy: 0.001)
        XCTAssertEqual(merged.bubbleMuted, edited.bubbleMuted)
        XCTAssertEqual(merged.lastMode, .keyboard)
        XCTAssertEqual(merged.bubbleWidth, 160)
        XCTAssertEqual(merged.location, CGPoint(x: 0.25, y: 0.75))

        // Owner-initiated type() persists; forced fallback does not overwrite saved .voice.
        let (session, observer) = try self.makeSessionAndObserver(root: root)
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        let stage = GlowStage(makeTransport: { _, scope, _, read in FakeGlowStageTransport(scope: scope, read: read) })
        let prefsFile = root.appendingPathComponent("session-prefs.json")
        var initial = GlowPreferences()
        initial.lastMode = .voice
        XCTAssertTrue(initial.save(to: prefsFile))

        let ctrl = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: prefsFile,
            draftRoot: root.appendingPathComponent("d-prefs", isDirectory: true)
        )
        ctrl.enterActiveForTesting()
        ctrl.handleMicrophoneUnavailable(.unavailable)
        XCTAssertEqual(GlowPreferences.load(from: prefsFile).lastMode, .voice, "forced unavailable fallback must not overwrite lastMode")
        ctrl.end(reason: .dismantle)
        XCTAssertEqual(GlowPreferences.load(from: prefsFile).lastMode, .voice, "end() after forced fallback must not overwrite lastMode")
        await session.waitForFinish()

        let ctrl2 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: prefsFile,
            draftRoot: root.appendingPathComponent("d-prefs2", isDirectory: true)
        )
        ctrl2.enterActiveForTesting()
        ctrl2.type(true)
        XCTAssertEqual(GlowPreferences.load(from: prefsFile).lastMode, .keyboard)
        ctrl2.type(false)
        XCTAssertEqual(GlowPreferences.load(from: prefsFile).lastMode, .voice)
        ctrl2.end(reason: .dismantle)
        await session.waitForFinish()

        // initialTyping: true without calling type() persists .keyboard on end().
        let ctrl3 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: prefsFile,
            draftRoot: root.appendingPathComponent("d-prefs3", isDirectory: true)
        )
        ctrl3.enterActiveForTesting()
        ctrl3.end(reason: .command)
        XCTAssertEqual(GlowPreferences.load(from: prefsFile).lastMode, .keyboard)
        await session.waitForFinish()

        // Denied-mic forced fallback preserves saved .voice lastMode through end().
        var voiceSaved = GlowPreferences()
        voiceSaved.lastMode = .voice
        XCTAssertTrue(voiceSaved.save(to: prefsFile))
        let ctrl4 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .denied },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: prefsFile,
            draftRoot: root.appendingPathComponent("d-prefs4", isDirectory: true)
        )
        ctrl4.enterActiveForTesting()
        XCTAssertTrue(ctrl4.typing)
        XCTAssertEqual(GlowPreferences.load(from: prefsFile).lastMode, .voice)
        ctrl4.end(reason: .command)
        XCTAssertEqual(GlowPreferences.load(from: prefsFile).lastMode, .voice, "denied-mic forced fallback must preserve saved voice lastMode")
        await session.waitForFinish()
    }

    // MARK: - AC6: Lifecycle, exit reasons, !ownsStage, guide, keyboard focus & hidden safety

    @MainActor
    func testControllerExitReasonsCoverExclusionSlideKeyboardFocusAndHiddenSafety() async throws {
        let root = try self.makeScratch()
        let (session, observer) = try self.makeSessionAndObserver(root: root)
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        let (window, priorKeyWindow) = self.makeKeyWindow()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            priorKeyWindow?.makeKeyAndVisible()
        }

        // 1. !ownsStage never mounts cover; stage.onCover fires onStageCover without throwing; slide has no bubble clamp.
        let stage = GlowStage(makeTransport: { _, scope, _, read in FakeGlowStageTransport(scope: scope, read: read) })
        var stageCoverCalls = 0
        var slides: [CGFloat] = []
        let ctrl = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("p1.json"),
            draftRoot: root.appendingPathComponent("d1", isDirectory: true),
            isCurtainCleared: false,
            onSlide: { slides.append($0) },
            onStageCover: { stageCoverCalls += 1 }
        )
        ctrl.loadViewIfNeeded()
        XCTAssertFalse(ctrl.hasMountedCover)
        stage.onCover?()
        XCTAssertEqual(stageCoverCalls, 1)
        ctrl.bubble.frame = CGRect(x: 20, y: 0, width: 100, height: 148)
        ctrl.slide(to: 0)
        XCTAssertEqual(slides.last, 0)
        ctrl.end(reason: .dismantle)

        // 2. Exit reasons: deactivate, interrupt, background (never .command).
        func verifyExitReason(trigger: (GlowController) -> Void, expected: GlowDismissReason) {
            var recorded: GlowDismissReason?
            let c = GlowController(
                session: session,
                library: library,
                observer: observer,
                initialTyping: false,
                recordPermission: { .granted },
                cameraAuthorizationStatus: { .denied },
                sceneActiveOverride: { true },
                stage: stage,
                preferencesFile: root.appendingPathComponent("exit-\(UUID().uuidString).json"),
                draftRoot: root.appendingPathComponent("exit-d-\(UUID().uuidString)", isDirectory: true),
                dismissWithReason: { reason, _ in recorded = reason }
            )
            c.enterActiveForTesting()
            trigger(c)
            XCTAssertEqual(recorded, expected)
            XCTAssertNil(GlowController.current)
        }

        verifyExitReason(trigger: { $0.handleSceneWillDeactivate() }, expected: .deactivated)
        verifyExitReason(trigger: { _ in
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
        }, expected: .interrupted)

        // 3. Auto-keyboard gating + reverse order + canBecomeFirstResponder in voice mode.
        let kbCtrl = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("kb.json"),
            draftRoot: root.appendingPathComponent("kb-d", isDirectory: true),
            isCurtainCleared: false
        )
        window.rootViewController = kbCtrl
        window.makeKeyAndVisible()
        kbCtrl.enterActiveForTesting()
        XCTAssertFalse(kbCtrl.editor.isFirstResponder, "keyboard must not focus while curtain is not cleared")
        kbCtrl.notifyCurtainCleared()
        await self.waitUntil("editor focused after curtain cleared") { kbCtrl.editor.isFirstResponder }
        kbCtrl.type(false)
        XCTAssertTrue(kbCtrl.canBecomeFirstResponder, "voice mode must accept hardware key commands")
        kbCtrl.end(reason: .dismantle)
        XCTAssertFalse(kbCtrl.canBecomeFirstResponder)

        // Reverse order: notifyCurtainCleared before active().
        let revCtrl = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("rev.json"),
            draftRoot: root.appendingPathComponent("rev-d", isDirectory: true),
            isCurtainCleared: false
        )
        window.rootViewController = revCtrl
        window.makeKeyAndVisible()
        revCtrl.notifyCurtainCleared()
        revCtrl.enterActiveForTesting()
        await self.waitUntil("editor focused immediately when already cleared") { revCtrl.editor.isFirstResponder }
        revCtrl.end(reason: .dismantle)

        // end() before notifyCurtainCleared() leaves editor unfocused.
        let endedBeforeClear = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("end-before-clear.json"),
            draftRoot: root.appendingPathComponent("ebc-d", isDirectory: true),
            isCurtainCleared: false
        )
        window.rootViewController = endedBeforeClear
        window.makeKeyAndVisible()
        endedBeforeClear.enterActiveForTesting()
        endedBeforeClear.end(reason: .command)
        endedBeforeClear.notifyCurtainCleared()
        XCTAssertFalse(endedBeforeClear.editor.isFirstResponder, "editor must stay unfocused if end() ran before notifyCurtainCleared()")

        // 4. waitUntilHidden resolves after markCovered and within keyboardHideFallback when hide notification is dropped,
        //    then releases the acquired GlowSession lease cleanly.
        let (hiddenSession, hiddenObserver) = try self.makeSessionAndObserver(root: root.appendingPathComponent("s4", isDirectory: true))
        let hiddenLibrary = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("hid-cache", isDirectory: true)))
        hiddenLibrary.seedUITest()
        let hiddenGuideKey = hiddenLibrary.guideKey
        defer { UserDefaults.standard.removeObject(forKey: hiddenGuideKey) }
        hiddenLibrary.guideSeen = false
        let hiddenStage = GlowStage(
            makeTransport: { _, scope, _, read in FakeGlowStageTransport(scope: scope, read: read) },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero
        )
        hiddenStage.show(.stars, bundle: try XCTUnwrap(hiddenLibrary.bundle).preview)
        await self.waitUntil("hiddenStage visible") { hiddenStage.isVisible }
        let hiddenCtrl = GlowController(
            session: hiddenSession,
            library: hiddenLibrary,
            observer: hiddenObserver,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: hiddenStage,
            stagedRevision: hiddenLibrary.revision,
            preferencesFile: root.appendingPathComponent("hid.json"),
            draftRoot: root.appendingPathComponent("hid-d", isDirectory: true),
            isCurtainCleared: true,
            keyboardHideFallback: .milliseconds(50)
        )
        var teardownHiddenWindow: (() -> Void)? = await self.hostInFreshWindow(hiddenCtrl)
        defer { teardownHiddenWindow?() }
        await self.waitUntil("hiddenCtrl acquired session") { GlowController.current === hiddenCtrl }
        NotificationCenter.default.post(
            name: UIResponder.keyboardWillShowNotification,
            object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 500, width: 390, height: 344)]
        )
        hiddenCtrl.end(reason: .interactive, velocity: -500)
        XCTAssertNil(GlowController.current)
        XCTAssertFalse(hiddenCtrl.isHidden)
        hiddenCtrl.markCovered()
        XCTAssertFalse(hiddenCtrl.isHidden, "isHidden must stay false while keyboard hide is pending")
        let start = ContinuousClock.now
        await hiddenCtrl.waitUntilHidden()
        let elapsed = ContinuousClock.now - start
        XCTAssertTrue(hiddenCtrl.isHidden)
        XCTAssertLessThan(elapsed, .seconds(1))
        // Calling markHidden a second time is a safe no-op (no double-resume).
        hiddenCtrl.markHidden()
        await hiddenSession.waitForFinish()
        let reacquired = UUID()
        let ok = await hiddenSession.acquire(reacquired, observer: hiddenObserver)
        XCTAssertTrue(ok)
        hiddenSession.finish(reacquired, capture: nil)
        await hiddenSession.waitForFinish()
        teardownHiddenWindow?()
        teardownHiddenWindow = nil

        // 5. Guide gate when !library.guideSeen: viewDidAppear sets GlowController.current and presents guide without starting capture.
        let (guideSession, guideObserver) = try self.makeSessionAndObserver(root: root.appendingPathComponent("s5", isDirectory: true))
        let seededLibrary = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("seed-cache", isDirectory: true)))
        seededLibrary.seedUITest()
        let guideKey = seededLibrary.guideKey
        defer { UserDefaults.standard.removeObject(forKey: guideKey) }
        seededLibrary.guideSeen = false
        let guideStage = GlowStage(
            makeTransport: { _, scope, _, read in FakeGlowStageTransport(scope: scope, read: read) },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero
        )
        let guideBundle = try XCTUnwrap(seededLibrary.bundle)
        guideStage.show(.stars, bundle: guideBundle.preview)
        await self.waitUntil("guideStage visible") { guideStage.isVisible }

        var bgReason: GlowDismissReason?
        let guideCtrl = GlowController(
            session: guideSession,
            library: seededLibrary,
            observer: guideObserver,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: guideStage,
            stagedRevision: seededLibrary.revision,
            preferencesFile: root.appendingPathComponent("guide.json"),
            draftRoot: root.appendingPathComponent("guide-d", isDirectory: true),
            dismissWithReason: { reason, _ in bgReason = reason }
        )
        var teardownGuideWindow: (() -> Void)? = await self.hostInFreshWindow(guideCtrl)
        defer { teardownGuideWindow?() }
        await self.waitUntil("guide presented after acquire + verify") { guideCtrl.isShowingGuide }
        XCTAssertTrue(GlowController.current === guideCtrl)
        XCTAssertFalse(guideCtrl.started)

        // Posting UIScene.didEnterBackgroundNotification dispatches .backgrounded (never .command).
        let scene = try XCTUnwrap(guideCtrl.view.window?.windowScene, "hosted test window must belong to a UIWindowScene")
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertEqual(bgReason, .backgrounded)
        XCTAssertNil(GlowController.current)
        await guideSession.waitForFinish()
        teardownGuideWindow?()
        teardownGuideWindow = nil

        // 6. Reduce Motion alone enables cross-fade even when prefersCrossFade is false.
        XCTAssertTrue(GlowCoverHost.shouldUseCrossFade(reduceMotion: true, prefersCrossFade: false))
        XCTAssertTrue(GlowCoverHost.shouldUseCrossFade(reduceMotion: false, prefersCrossFade: true))
        XCTAssertFalse(GlowCoverHost.shouldUseCrossFade(reduceMotion: false, prefersCrossFade: false))

        // 7. Denied-mic fallback while !isCurtainCleared defers keyboard focus until cleared;
        //    and switching back to voice before clear cancels pending keyboard focus.
        var perm7: AVAudioApplication.recordPermission = .denied
        let deniedCtrl = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { perm7 },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("denied7.json"),
            draftRoot: root.appendingPathComponent("denied7-d", isDirectory: true),
            isCurtainCleared: false
        )
        window.rootViewController = deniedCtrl
        window.makeKeyAndVisible()
        deniedCtrl.enterActiveForTesting()
        XCTAssertTrue(deniedCtrl.typing)
        XCTAssertFalse(deniedCtrl.editor.isFirstResponder)
        deniedCtrl.applyRequestedMode(typing: true)
        XCTAssertFalse(deniedCtrl.editor.isFirstResponder)
        perm7 = .granted
        deniedCtrl.type(false)
        deniedCtrl.notifyCurtainCleared()
        XCTAssertFalse(deniedCtrl.editor.isFirstResponder)
        deniedCtrl.end(reason: .dismantle)

        // When cleared, denied-mic fallback keeps editor focused (does not steal focus to controller).
        let deniedCleared = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .denied },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("denied8.json"),
            draftRoot: root.appendingPathComponent("denied8-d", isDirectory: true),
            isCurtainCleared: true
        )
        window.rootViewController = deniedCleared
        window.makeKeyAndVisible()
        deniedCleared.enterActiveForTesting()
        await self.waitUntil("editor focused on denied-mic fallback when cleared") { deniedCleared.editor.isFirstResponder }
        deniedCleared.end(reason: .dismantle)
        await session.waitForFinish()
    }

    @MainActor
    func testCoordinatorBackgroundWhileOpenWithoutControllerSyncExitsTargetModeAndEdge() async throws {
        var transports: [FakeGlowStageTransport] = []
        let stage = GlowStage(
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = .stars
                transports.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero,
            deadlineTimeout: .seconds(5)
        )
        var prefs = GlowPreferences()
        prefs.lastMode = .voice
        var loadCalls = 0
        var commitCalled = 0
        var holdCommit = false
        var commitGate: CheckedContinuation<Void, Never>?

        let coordinator = GlowCurtainCoordinator(
            stage: stage,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .authorized },
            loadPreferences: {
                loadCalls += 1
                return prefs
            },
            reducedMotionProvider: { false },
            sceneRewarmDebounce: .zero,
            openFallbackDelay: .milliseconds(40),
            dismissFallbackDelay: .milliseconds(40),
            waitForCommit: {
                commitCalled += 1
                if holdCommit {
                    await withCheckedContinuation { commitGate = $0 }
                }
            }
        )

        let pendingGlowOpen = PendingGlowOpenState()
        var coordinatorClearCalls = 0
        coordinator.onClearPresentation = { id in
            coordinatorClearCalls += 1
            pendingGlowOpen.clearCoverPresented(matching: id)
        }
        // Mimic pre-mount controllerBox.current == nil: onForceEnd is a no-op.
        coordinator.onForceEnd = { _ in }

        let bundle = try self.makeBundle(words: ["cedar"])
        let activeEnv = GlowCurtainEnvironment(
            isGlowReady: true,
            isSceneActive: true,
            isBackground: false,
            isKeyScene: true,
            isShelfOpen: false,
            hasBlockingPresentation: false,
            bundle: bundle,
            revision: UUID(),
            containerMetrics: GlowContainerMetrics(width: 390, height: 844),
            isForegroundActiveForCommit: true
        )
        coordinator.syncEnvironment(activeEnv)
        await self.waitUntil("warm stage visible") { coordinator.stageVisible }

        // Edge is false at rest.
        XCTAssertFalse(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: false))

        // 1. Pre-mount background while .open(id) closes, retires stage, and clears isCoverPresented via onClearPresentation.
        let openID = UUID()
        pendingGlowOpen.markCoverPresented(openID)
        coordinator.commitOpen(id: openID, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        XCTAssertEqual(coordinator.phase, .open(openID))
        XCTAssertTrue(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: false), "edge must stay visible on frame 0 of open spring")
        XCTAssertFalse(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: true))

        var bgEnv = activeEnv
        bgEnv.isBackground = true
        bgEnv.isSceneActive = false
        let commitsBeforeBG = commitCalled
        coordinator.syncEnvironment(bgEnv)
        XCTAssertEqual(coordinator.phase, .closed)
        XCTAssertEqual(coordinator.offset, 0)
        XCTAssertNil(coordinator.activePresentation)
        XCTAssertFalse(stage.isMounted)
        XCTAssertFalse(pendingGlowOpen.isCoverPresented, "onClearPresentation must clear isCoverPresented when pendingDismiss is nil")
        XCTAssertEqual(coordinatorClearCalls, 1)
        XCTAssertEqual(commitCalled, commitsBeforeBG)

        // 2. completeDismissSynchronously refreshes targetMode from peekPreferences without reading disk and does not double-clear.
        coordinator.syncEnvironment(activeEnv)
        await self.waitUntil("re-warmed after background") { transports.count == 2 && coordinator.stageVisible }
        let openID2 = UUID()
        pendingGlowOpen.markCoverPresented(openID2)
        coordinator.commitOpen(id: openID2, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        await self.waitUntil("curtain cleared") { coordinator.isCurtainCleared }
        XCTAssertFalse(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: false), "edge hides once curtain is cleared")

        coordinator.updateDismissSlide(progress: 0.85, usesCrossFade: false)
        XCTAssertTrue(coordinator.isInteractiveSlide)
        XCTAssertTrue(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: false))

        prefs.lastMode = .keyboard
        coordinator.handlePreferencesChanged()
        XCTAssertEqual(coordinator.peekPreferences.preferredMode, .keyboard)
        XCTAssertEqual(coordinator.targetMode, .voice)

        let loadsBeforeSync = loadCalls
        let clearsBeforeSync = coordinatorClearCalls
        var pendingClears = 0
        let commitsBeforeSync = commitCalled
        coordinator.beginDismiss(
            id: openID2,
            reason: .backgrounded,
            velocity: 0,
            usesCrossFade: false,
            markCovered: {},
            waitForHidden: {},
            onClearPresentation: { id in
                pendingClears += 1
                pendingGlowOpen.clearCoverPresented(matching: id)
            },
            onComplete: { _ in }
        )
        XCTAssertEqual(coordinator.phase, .closed)
        XCTAssertEqual(coordinator.targetMode, .keyboard, "completeDismissSynchronously must refresh targetMode from peekPreferences")
        XCTAssertEqual(loadCalls, loadsBeforeSync, "completeDismissSynchronously must not read preferences from disk")
        XCTAssertEqual(pendingClears, 1)
        XCTAssertEqual(coordinatorClearCalls, clearsBeforeSync, "must not double-clear via coordinator.onClearPresentation when pendingDismiss exists")
        XCTAssertEqual(commitCalled, commitsBeforeSync, "synchronous exit must skip waitForCommit")

        // 3. Remaining synchronous exit reasons skip waitForCommit.
        for reason in [GlowDismissReason.deactivated, .dismantle, .unlinked] {
            let sid = UUID()
            coordinator.commitOpen(id: sid, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
            let before = commitCalled
            coordinator.beginDismiss(
                id: sid,
                reason: reason,
                velocity: 0,
                usesCrossFade: false,
                markCovered: {},
                waitForHidden: {},
                onClearPresentation: { _ in },
                onComplete: { _ in }
            )
            XCTAssertEqual(coordinator.phase, .closed, "reason=\(reason)")
            XCTAssertEqual(commitCalled, before, "reason=\(reason) must skip waitForCommit")
        }

        // 4. In-flight .dismissing suspended in waitForCommit completes synchronously when !isGlowReady.
        coordinator.syncEnvironment(activeEnv)
        await self.waitUntil("stage mounted for unready test") { stage.isMounted }
        let unreadyID = UUID()
        pendingGlowOpen.markCoverPresented(unreadyID)
        coordinator.commitOpen(id: unreadyID, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        holdCommit = true
        var unreadyCovered = false
        var unreadyCleared = false
        var unreadyCompleted = false
        coordinator.beginDismiss(
            id: unreadyID,
            reason: .interactive,
            velocity: -200,
            usesCrossFade: false,
            markCovered: { unreadyCovered = true },
            waitForHidden: {},
            onClearPresentation: { id in
                unreadyCleared = true
                pendingGlowOpen.clearCoverPresented(matching: id)
            },
            onComplete: { _ in unreadyCompleted = true }
        )
        XCTAssertTrue(coordinator.isDismissing)
        XCTAssertTrue(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: false), "edge stays visible during dismiss spring")
        await self.waitUntil("unready dismiss reaches waitForCommit") { commitGate != nil }
        XCTAssertFalse(unreadyCovered)
        XCTAssertFalse(unreadyCleared)
        XCTAssertFalse(unreadyCompleted)
        var unreadyEnv = activeEnv
        unreadyEnv.isGlowReady = false
        coordinator.syncEnvironment(unreadyEnv)
        XCTAssertEqual(coordinator.phase, .closed)
        XCTAssertEqual(coordinator.offset, 0)
        XCTAssertTrue(unreadyCovered)
        XCTAssertTrue(unreadyCleared)
        XCTAssertTrue(unreadyCompleted)
        XCTAssertFalse(pendingGlowOpen.isCoverPresented)
        XCTAssertFalse(stage.isMounted)
        commitGate?.resume()
        commitGate = nil
        holdCommit = false

        // 5. cancelPeek keeps edge visible via isCancellingPeek until completion/fallback and clears synchronously on reset.
        coordinator.beginPeek(mode: .voice)
        coordinator.updatePeek(offset: 40)
        XCTAssertTrue(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: false))
        coordinator.cancelPeek(usesCrossFade: false)
        XCTAssertTrue(coordinator.isCancellingPeek)
        XCTAssertTrue(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: false))
        await self.waitUntil("cancelPeek settles") { coordinator.phase == .closed && !coordinator.isCancellingPeek }
        XCTAssertFalse(GlowCoverHost.shouldShowCurtainEdge(curtain: coordinator, usesCrossFade: false))

        coordinator.beginPeek(mode: .voice)
        coordinator.updatePeek(offset: 30)
        coordinator.cancelPeek(usesCrossFade: false)
        XCTAssertTrue(coordinator.isCancellingPeek)
        coordinator.syncEnvironment(bgEnv)
        XCTAssertFalse(coordinator.isCancellingPeek)
        XCTAssertEqual(coordinator.phase, .closed)
    }

    @MainActor
    func testPullDownDoesNotLatchOnPresentedViewControllerAndReChecksLiveState() async throws {
        let root = try self.makeScratch()
        let pairing = StoredPairing(
            instanceID: try CertChain.journalID(ofCAChainPEM: CertlessTrustConstants.caPEM),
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
        let confStore = JournalSendConfirmationStore.memory(initialRecord: nil, initialMarker: true)
        try confStore.writeRecord(for: pairing)
        let store = PairingCredentialStore(
            confirmationStore: confStore,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )
        let config = AppConfig(confirmationStore: confStore, store: store)
        let (session, observer) = try self.makeSessionAndObserver(root: root)
        config.glowSession = session
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        library.seedUITest()
        let guideKey = library.guideKey
        defer { UserDefaults.standard.removeObject(forKey: guideKey) }
        config.glow = library

        let stage = GlowStage(
            makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) },
            readyPollInterval: .milliseconds(1),
            snapshotPollInterval: .milliseconds(1),
            deliveryInterval: .zero
        )
        var bridgePrefs = GlowPreferences()
        bridgePrefs.lastMode = .keyboard
        var bridgeLoadCalls = 0
        let curtain = GlowCurtainCoordinator(
            stage: stage,
            loadPreferences: {
                bridgeLoadCalls += 1
                return bridgePrefs
            },
            sceneRewarmDebounce: .zero,
            dismissFallbackDelay: .milliseconds(40),
            waitForCommit: {}
        )
        let pending = PendingGlowOpenState()

        let model = GlowPullDownHostModel()
        let host = UIHostingController(
            rootView: GlowPullDownHostView(model: model, curtain: curtain)
                .environment(config)
                .environment(observer)
                .environment(pending)
                .environment(\.scenePhase, .active)
        )
        let (window, priorKeyWindow) = self.makeKeyWindow()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            priorKeyWindow?.makeKeyAndVisible()
        }

        await self.waitUntil("curtain synced with blocking presentation") { curtain.isPullBlocked }
        let sheet = UIViewController()
        host.present(sheet, animated: false)
        XCTAssertNotNil(window.rootViewController?.presentedViewController)

        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let probe = UIView()
        scrollView.addSubview(probe)
        window.addSubview(scrollView)
        defer { scrollView.removeFromSuperview() }
        let bridge = GlowPullDownBridge.Coordinator(curtain: curtain)
        bridge.attachIfNeeded(from: probe)
        defer { bridge.detach() }

        // Clear SwiftUI's blocking flag while UIKit still has the sheet presented.
        model.hasBlockingPresentation = false
        await self.waitUntil("isPullBlocked clears even while UIKit sheet is still presented") { !curtain.isPullBlocked }
        XCTAssertFalse(bridge.canBeginPull(in: scrollView), "live presentedViewController must still block pull")
        bridge.handlePanState(.began, translationY: 20, velocityY: 50)
        XCTAssertEqual(curtain.phase, .closed)

        // Dismiss via UIKit without toggling any SwiftUI state; pull must recover immediately.
        host.dismiss(animated: false)
        await self.waitUntil("UIKit sheet dismissed") { window.rootViewController?.presentedViewController == nil }
        XCTAssertTrue(bridge.canBeginPull(in: scrollView))

        // GlowController.current blocks live pull.
        let activeCtrl = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("live-p.json"),
            draftRoot: root.appendingPathComponent("live-d", isDirectory: true)
        )
        GlowController.current = activeCtrl
        XCTAssertFalse(bridge.canBeginPull(in: scrollView))
        GlowController.current = nil
        activeCtrl.end(reason: .dismantle)

        // startPeek re-checks isPullBlocked between .began (inside deadzone) and .changed,
        // and .began inside deadzone does not read preferences from disk.
        let loadsBeforeDeadzone = bridgeLoadCalls
        bridge.handlePanState(.began, translationY: 2, velocityY: 10)
        XCTAssertEqual(bridgeLoadCalls, loadsBeforeDeadzone)
        curtain.isPullBlocked = true
        bridge.handlePanState(.changed, translationY: 24, velocityY: 80)
        XCTAssertEqual(curtain.phase, .closed)
        XCTAssertEqual(bridgeLoadCalls, loadsBeforeDeadzone)
        bridge.handlePanState(.ended, translationY: 24, velocityY: 0)
        curtain.isPullBlocked = false

        // Crossing deadzone reads preferences once via curtain's injected loader and carries preferredMode.
        var commitCalls = 0
        var committedMode: GlowStartMode?
        curtain.onPullDownCommit = { mode, _ in
            commitCalls += 1
            committedMode = mode
        }
        let loadsBeforePeek = bridgeLoadCalls
        bridge.handlePanState(.began, translationY: 24, velocityY: 50)
        XCTAssertEqual(bridgeLoadCalls, loadsBeforePeek + 1)
        XCTAssertEqual(curtain.targetMode, .keyboard)
        XCTAssertEqual(curtain.phase, .peeking)
        curtain.cancelPeek(usesCrossFade: false)
        XCTAssertTrue(curtain.isCancellingPeek)
        bridge.handlePanState(.changed, translationY: 120, velocityY: 600)
        bridge.handlePanState(.ended, translationY: 120, velocityY: 600)
        XCTAssertEqual(commitCalls, 0)
        XCTAssertNil(committedMode)
        await self.waitUntil("cancelled peek finishes") { curtain.phase == .closed }

        // .changed and .ended bail out if coordinator transitions to .open externally.
        bridge.handlePanState(.began, translationY: 24, velocityY: 50)
        XCTAssertEqual(curtain.phase, .peeking)
        let extID = UUID()
        curtain.commitOpen(id: extID, mode: .voice, isShortcut: true, velocity: 0, usesCrossFade: false)
        bridge.handlePanState(.changed, translationY: 10, velocityY: 0)
        bridge.handlePanState(.ended, translationY: 10, velocityY: 0)
        XCTAssertEqual(curtain.phase, .open(extID))
        XCTAssertEqual(commitCalls, 0)
        curtain.teardown()
    }

    @MainActor
    func testWarmStageReuseSendsDictionaryWithoutRemount() async throws {
        let root = try self.makeScratch()
        let (session, observer) = try self.makeSessionAndObserver(root: root)
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        let bundle = try self.makeBundle(words: ["cedar", "river"])
        library.seedUITest(bundle: bundle)
        let guideKey = library.guideKey
        defer { UserDefaults.standard.removeObject(forKey: guideKey) }
        library.guideSeen = false

        var transports: [FakeGlowStageTransport] = []
        let stage = GlowStage(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = .stars
                transports.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero,
            deadlineTimeout: .seconds(5)
        )
        stage.show(.stars, bundle: bundle.preview)
        await self.waitUntil("warm stage visible") { stage.isVisible }
        XCTAssertEqual(transports.count, 1)
        XCTAssertTrue(transports[0].sentDictionaries().isEmpty)
        XCTAssertEqual(transports[0].sentLifecycles(), ["quiesced"])

        let ctrl = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            stagedRevision: library.revision,
            preferencesFile: root.appendingPathComponent("warm-p.json"),
            draftRoot: root.appendingPathComponent("warm-d", isDirectory: true)
        )
        let (window, priorKeyWindow) = self.makeKeyWindow()
        window.rootViewController = ctrl
        window.makeKeyAndVisible()
        defer {
            ctrl.end(reason: .dismantle)
            window.isHidden = true
            window.rootViewController = nil
            priorKeyWindow?.makeKeyAndVisible()
        }

        await self.waitUntil("controller acquired and presented guide") { ctrl.isShowingGuide }
        await self.waitUntil("warm stage received active lifecycle") { transports[0].sentLifecycles().last == "active" }
        XCTAssertEqual(transports.count, 1, "refresh() must reuse mounted warm stage without calling show() again")
        XCTAssertEqual(transports[0].closeCount, 0)
        XCTAssertEqual(transports[0].sentDictionaries(), [["cedar", "river"]])

        ctrl.end(reason: .dismantle)
        await session.waitForFinish()
    }

    @MainActor
    func testControllerStageFailureDuringDismissIgnoredAndDeactivateUpgradesMidDismiss() async throws {
        let root = try self.makeScratch()

        // Part A: stage failure / cover / visible during clean dismiss must not set session.issue or fire callbacks.
        let (sessionA, observerA) = try self.makeSessionAndObserver(root: root.appendingPathComponent("a", isDirectory: true))
        let libraryA = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache-a", isDirectory: true)))
        let bundleA = try self.makeBundle()
        libraryA.seedUITest(bundle: bundleA)
        let guideKeyA = libraryA.guideKey
        defer { UserDefaults.standard.removeObject(forKey: guideKeyA) }
        libraryA.guideSeen = false

        var transportsA: [FakeGlowStageTransport] = []
        let stageA = GlowStage(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = .stars
                transportsA.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero
        )
        let coordinatorA = GlowCurtainCoordinator(
            stage: stageA,
            loadPreferences: { GlowPreferences() },
            sceneRewarmDebounce: .zero,
            dismissFallbackDelay: .milliseconds(40),
            waitForCommit: {}
        )
        let envA = GlowCurtainEnvironment(
            isGlowReady: true,
            isSceneActive: true,
            isBackground: false,
            isKeyScene: true,
            isShelfOpen: false,
            hasBlockingPresentation: false,
            bundle: bundleA,
            revision: libraryA.revision,
            containerMetrics: GlowContainerMetrics(width: 390, height: 844),
            isForegroundActiveForCommit: true
        )
        coordinatorA.syncEnvironment(envA)
        await self.waitUntil("stageA visible") { coordinatorA.stageVisible }

        let idA = UUID()
        coordinatorA.commitOpen(id: idA, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        var coverEventsAfterEnd = 0
        var visibleEventsAfterEnd = 0
        var endedA = false
        weak var ctrlARef: GlowController?
        let ctrlA = GlowController(
            session: sessionA,
            library: libraryA,
            observer: observerA,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stageA,
            stagedRevision: libraryA.revision,
            preferencesFile: root.appendingPathComponent("a.json"),
            draftRoot: root.appendingPathComponent("da", isDirectory: true),
            onStageVisible: { if endedA { visibleEventsAfterEnd += 1 } },
            onStageCover: { if endedA { coverEventsAfterEnd += 1 } },
            dismissWithReason: { reason, velocity in
                coordinatorA.beginDismiss(
                    id: idA,
                    reason: reason,
                    velocity: velocity,
                    usesCrossFade: false,
                    markCovered: { ctrlARef?.markCovered() },
                    waitForHidden: { await ctrlARef?.waitUntilHidden() },
                    onClearPresentation: { _ in },
                    onComplete: { _ in }
                )
            }
        )
        ctrlARef = ctrlA
        var teardownWindowA: (() -> Void)? = await self.hostInFreshWindow(ctrlA)
        defer { teardownWindowA?() }
        await self.waitUntil("ctrlA active with guide") { ctrlA.isShowingGuide }

        endedA = true
        ctrlA.end(reason: .interactive, velocity: -200)
        XCTAssertEqual(coordinatorA.phase, .dismissing(idA))
        XCTAssertNil(sessionA.issue)

        // Simulate WebContent crash and repeated stage failure/cover/visible while dismissing.
        let transportA = try XCTUnwrap(transportsA.first)
        transportA.simulateCrash()
        stageA.onFailure?()
        stageA.onCover?()
        stageA.onVisible?()
        XCTAssertNil(sessionA.issue, "stage failure during clean dismiss must not record openfailed issue")
        XCTAssertEqual(coverEventsAfterEnd, 0)
        XCTAssertEqual(visibleEventsAfterEnd, 0)
        coordinatorA.teardown()
        await sessionA.waitForFinish()
        teardownWindowA?()
        teardownWindowA = nil

        // Part B: .deactivated arriving mid-dismiss upgrades synchronously to .closed without waitForCommit;
        // repeated .backgrounded after already .closed is a harmless no-op.
        let (sessionB, observerB) = try self.makeSessionAndObserver(root: root.appendingPathComponent("b", isDirectory: true))
        let libraryB = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache-b", isDirectory: true)))
        let bundleB = try self.makeBundle()
        libraryB.seedUITest(bundle: bundleB)
        let guideKeyB = libraryB.guideKey
        defer { UserDefaults.standard.removeObject(forKey: guideKeyB) }
        libraryB.guideSeen = false

        var transportsB: [FakeGlowStageTransport] = []
        let stageB = GlowStage(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = .stars
                transportsB.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero
        )
        var commitCalledB = 0
        let coordinatorB = GlowCurtainCoordinator(
            stage: stageB,
            loadPreferences: { GlowPreferences() },
            sceneRewarmDebounce: .zero,
            dismissFallbackDelay: .seconds(5),
            waitForCommit: { commitCalledB += 1 }
        )
        let envB = GlowCurtainEnvironment(
            isGlowReady: true,
            isSceneActive: true,
            isBackground: false,
            isKeyScene: true,
            isShelfOpen: false,
            hasBlockingPresentation: false,
            bundle: bundleB,
            revision: libraryB.revision,
            containerMetrics: GlowContainerMetrics(width: 390, height: 844),
            isForegroundActiveForCommit: true
        )
        coordinatorB.syncEnvironment(envB)
        await self.waitUntil("stageB visible") { coordinatorB.stageVisible }

        let idB = UUID()
        let pendingB = PendingGlowOpenState()
        pendingB.markCoverPresented(idB)
        coordinatorB.commitOpen(id: idB, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        weak var ctrlBRef: GlowController?
        let ctrlB = GlowController(
            session: sessionB,
            library: libraryB,
            observer: observerB,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stageB,
            stagedRevision: libraryB.revision,
            preferencesFile: root.appendingPathComponent("b.json"),
            draftRoot: root.appendingPathComponent("db", isDirectory: true),
            dismissWithReason: { reason, velocity in
                coordinatorB.beginDismiss(
                    id: idB,
                    reason: reason,
                    velocity: velocity,
                    usesCrossFade: false,
                    markCovered: { ctrlBRef?.markCovered() },
                    waitForHidden: { await ctrlBRef?.waitUntilHidden() },
                    onClearPresentation: { cleared in pendingB.clearCoverPresented(matching: cleared) },
                    onComplete: { _ in }
                )
            }
        )
        ctrlBRef = ctrlB
        let teardownWindowB = await self.hostInFreshWindow(ctrlB)
        defer { teardownWindowB() }
        await self.waitUntil("ctrlB active with guide") { ctrlB.isShowingGuide }

        ctrlB.end(reason: .interactive, velocity: -100)
        XCTAssertEqual(coordinatorB.phase, .dismissing(idB))
        XCTAssertFalse(ctrlB.isHidden)

        // Deactivate mid-dismiss upgrades synchronously without invoking waitForCommit.
        ctrlB.handleSceneWillDeactivate()
        XCTAssertEqual(coordinatorB.phase, .closed)
        XCTAssertEqual(coordinatorB.offset, 0)
        XCTAssertTrue(ctrlB.isHidden)
        XCTAssertFalse(pendingB.isCoverPresented)
        XCTAssertEqual(transportsB.first?.closeCount, 1)
        XCTAssertEqual(commitCalledB, 0)

        // Repeated synchronous exit after already .closed is a harmless no-op.
        ctrlB.end(reason: .backgrounded)
        XCTAssertEqual(coordinatorB.phase, .closed)
        XCTAssertEqual(transportsB.first?.closeCount, 1)
        XCTAssertEqual(commitCalledB, 0)
        await sessionB.waitForFinish()
    }

    @MainActor
    func testStaleControllerSynchronousDismissDoesNotAffectReplacementSessionOrRefireComplete() async throws {
        let root = try self.makeScratch()
        let (session1, observer1) = try self.makeSessionAndObserver(root: root.appendingPathComponent("s1", isDirectory: true))
        let (session2, observer2) = try self.makeSessionAndObserver(root: root.appendingPathComponent("s2", isDirectory: true))
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        let bundle = try self.makeBundle()
        library.seedUITest(bundle: bundle)
        let guideKey = library.guideKey
        defer { UserDefaults.standard.removeObject(forKey: guideKey) }
        library.guideSeen = false

        let stage = GlowStage(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = .stars
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero
        )
        let coordinator = GlowCurtainCoordinator(
            stage: stage,
            loadPreferences: { GlowPreferences() },
            sceneRewarmDebounce: .zero,
            dismissFallbackDelay: .milliseconds(40),
            waitForCommit: {}
        )
        let env = GlowCurtainEnvironment(
            isGlowReady: true,
            isSceneActive: true,
            isBackground: false,
            isKeyScene: true,
            isShelfOpen: false,
            hasBlockingPresentation: false,
            bundle: bundle,
            revision: library.revision,
            containerMetrics: GlowContainerMetrics(width: 390, height: 844),
            isForegroundActiveForCommit: true
        )
        coordinator.syncEnvironment(env)

        let box = GlowHostControllerBox()
        let pending = PendingGlowOpenState()
        var completeCount1 = 0
        var completeCount2 = 0

        let id1 = UUID()
        pending.markCoverPresented(id1)
        coordinator.commitOpen(id: id1, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        let ctrl1 = GlowController(
            session: session1,
            library: library,
            observer: observer1,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("p1.json"),
            draftRoot: root.appendingPathComponent("d1", isDirectory: true),
            dismissWithReason: { reason, velocity in
                GlowCoverHost.dispatchDismiss(
                    id: id1,
                    reason: reason,
                    velocity: velocity,
                    curtain: coordinator,
                    box: box,
                    pendingGlowOpen: pending,
                    usesCrossFade: false,
                    onComplete: { completeCount1 += 1 }
                )
            }
        )
        box.set(ctrl1, id: id1)

        // Close id1 synchronously; a subsequent .dismantle when already .closed must not re-fire onComplete(id1).
        ctrl1.end(reason: .backgrounded)
        XCTAssertEqual(coordinator.phase, .closed)
        XCTAssertEqual(completeCount1, 1)
        XCTAssertNil(box.current)
        XCTAssertNil(box.currentID)
        XCTAssertFalse(pending.isCoverPresented)

        ctrl1.end(reason: .dismantle)
        XCTAssertEqual(completeCount1, 1, "stale .dismantle after close must not re-fire onComplete")

        // Open replacement session id2 while ctrl1 is still retained with its id1 dismiss callback.
        let id2 = UUID()
        pending.markCoverPresented(id2)
        coordinator.commitOpen(id: id2, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        let ctrl2 = GlowController(
            session: session2,
            library: library,
            observer: observer2,
            initialTyping: true,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: stage,
            preferencesFile: root.appendingPathComponent("p2.json"),
            draftRoot: root.appendingPathComponent("d2", isDirectory: true),
            dismissWithReason: { reason, velocity in
                GlowCoverHost.dispatchDismiss(
                    id: id2,
                    reason: reason,
                    velocity: velocity,
                    curtain: coordinator,
                    box: box,
                    pendingGlowOpen: pending,
                    usesCrossFade: false,
                    onComplete: { completeCount2 += 1 }
                )
            }
        )
        box.set(ctrl2, id: id2)

        var hidden2Resolved = false
        let waiter2 = Task { @MainActor in
            await ctrl2.waitUntilHidden()
            hidden2Resolved = true
        }
        await Task.yield()
        XCTAssertFalse(ctrl2.isHidden)
        XCTAssertFalse(hidden2Resolved)

        // Finished ctrl1 receives late .dismantle and .backgrounded while ctrl2 is live.
        ctrl1.end(reason: .dismantle)
        ctrl1.end(reason: .backgrounded)
        await Task.yield()

        XCTAssertTrue(box.current === ctrl2, "stale id1 dismiss must not clear ctrl2 from box")
        XCTAssertEqual(box.currentID, id2)
        XCTAssertFalse(ctrl2.isHidden, "stale id1 dismiss must not mark ctrl2 covered/hidden")
        XCTAssertFalse(hidden2Resolved, "stale id1 dismiss must not resolve ctrl2 waitUntilHidden")
        XCTAssertEqual(completeCount1, 1, "stale id1 dismiss must not re-fire onComplete")
        XCTAssertEqual(completeCount2, 0)
        XCTAssertTrue(pending.isCoverPresented, "stale id1 clear must not clear id2 isCoverPresented")
        XCTAssertEqual(coordinator.phase, .open(id2))

        // Clean up ctrl2 cleanly so waiter2 completes without leaking its continuation.
        ctrl2.end(reason: .dismantle)
        await waiter2.value
        XCTAssertTrue(hidden2Resolved)
        XCTAssertEqual(completeCount2, 1)
        XCTAssertNil(box.current)
        XCTAssertNil(box.currentID)
        XCTAssertFalse(pending.isCoverPresented)
        await session1.waitForFinish()
        await session2.waitForFinish()
    }

    // MARK: - Refactor AC1: Coherent vector intent, container metrics & startedAtTop thresholds

    func testVectorIntentContainerMetricsEffectiveSafeAreaAndStartedAtTopThresholds() {
        // Reproduced mixed-unit first sample: small vertical translation alongside horizontal velocity.
        XCTAssertTrue(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 0, y: 2.67),
            velocity: CGPoint(x: -46, y: 173)
        ))
        XCTAssertTrue(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 0, y: 40),
            velocity: .zero
        ))
        XCTAssertTrue(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: -60, y: 218),
            velocity: CGPoint(x: -120, y: 500)
        ))
        XCTAssertTrue(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 40, y: 60),
            velocity: .zero
        ))
        XCTAssertTrue(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 40, y: 40),
            velocity: .zero
        ))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 60, y: 45),
            velocity: CGPoint(x: 100, y: 90)
        ))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 100, y: 70),
            velocity: .zero
        ))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 50, y: 0),
            velocity: CGPoint(x: 200, y: 0)
        ))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 0, y: -40),
            velocity: CGPoint(x: 0, y: -200)
        ))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(translation: .zero, velocity: .zero))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: CGFloat.nan, y: 40),
            velocity: CGPoint(x: 0, y: 200)
        ))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 0, y: CGFloat.infinity),
            velocity: .zero
        ))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 0, y: 40),
            velocity: CGPoint(x: CGFloat.nan, y: 100)
        ))
        // Velocity-fallback boundary: hypot(0.4, 0.4) < 1 uses velocity as a whole vector.
        XCTAssertTrue(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 0.4, y: 0.4),
            velocity: CGPoint(x: 0, y: 200)
        ))
        XCTAssertFalse(GlowCurtainMath.isDownwardPullIntent(
            translation: CGPoint(x: 0.4, y: 0.4),
            velocity: CGPoint(x: 200, y: 100)
        ))

        // Symmetric upward dismiss intent.
        XCTAssertTrue(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: 0, y: -2.67),
            velocity: CGPoint(x: 46, y: -173)
        ))
        XCTAssertTrue(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: -60, y: -218),
            velocity: .zero
        ))
        XCTAssertTrue(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: 40, y: -60),
            velocity: .zero
        ))
        XCTAssertFalse(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: 60, y: -45),
            velocity: .zero
        ))
        XCTAssertFalse(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: 100, y: -70),
            velocity: .zero
        ))
        XCTAssertFalse(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: 0, y: 40),
            velocity: CGPoint(x: 0, y: 200)
        ))
        XCTAssertTrue(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: 0.4, y: -0.4),
            velocity: CGPoint(x: 0, y: -200)
        ))
        XCTAssertFalse(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: 0.4, y: -0.4),
            velocity: CGPoint(x: -200, y: -100)
        ))
        XCTAssertFalse(GlowCurtainMath.isUpwardDismissIntent(translation: .zero, velocity: .zero))
        XCTAssertFalse(GlowCurtainMath.isUpwardDismissIntent(
            translation: CGPoint(x: 0, y: -CGFloat.infinity),
            velocity: .zero
        ))

        // Container metrics reconstruct full-bleed window bounds and remain invariant on status-bar toggle.
        let full = GlowCurtainMath.containerMetrics(
            safeAreaSize: CGSize(width: 402, height: 778),
            safeAreaInsets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)
        )
        XCTAssertEqual(full.size, CGSize(width: 402, height: 874))
        XCTAssertEqual(full.safeArea, UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0))

        let statusBarHidden = GlowCurtainMath.containerMetrics(
            safeAreaSize: CGSize(width: 402, height: 840),
            safeAreaInsets: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 0)
        )
        XCTAssertEqual(statusBarHidden.size, CGSize(width: 402, height: 874))

        let rtl = GlowCurtainMath.containerMetrics(
            safeAreaSize: CGSize(width: 750, height: 390),
            safeAreaInsets: EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 34),
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(rtl.size, CGSize(width: 846, height: 411))
        XCTAssertEqual(rtl.safeArea, UIEdgeInsets(top: 0, left: 34, bottom: 21, right: 62))

        let sanitized = GlowCurtainMath.containerMetrics(
            safeAreaSize: CGSize(width: CGFloat.nan, height: -10),
            safeAreaInsets: EdgeInsets(top: CGFloat.infinity, leading: -5, bottom: 20, trailing: CGFloat.nan)
        )
        XCTAssertEqual(sanitized.size, CGSize(width: 0, height: 20))
        XCTAssertEqual(sanitized.safeArea, UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 0))

        // Effective safe area insets fallback.
        let windowInsets = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
        let windowBounds = CGRect(x: 0, y: 0, width: 402, height: 874)
        XCTAssertEqual(
            GlowCurtainMath.effectiveSafeAreaInsets(
                local: UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0),
                window: windowInsets,
                frameInWindow: windowBounds,
                windowBounds: windowBounds
            ),
            UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)
        )
        XCTAssertEqual(
            GlowCurtainMath.effectiveSafeAreaInsets(
                local: .zero,
                window: windowInsets,
                frameInWindow: windowBounds,
                windowBounds: windowBounds
            ),
            windowInsets
        )
        // Floating / inset iPad window does not inherit edges it does not touch.
        XCTAssertEqual(
            GlowCurtainMath.effectiveSafeAreaInsets(
                local: .zero,
                window: UIEdgeInsets(top: 24, left: 16, bottom: 20, right: 16),
                frameInWindow: CGRect(x: 40, y: 80, width: 600, height: 700),
                windowBounds: CGRect(x: 0, y: 0, width: 1024, height: 1366)
            ),
            .zero
        )
        // Detached / zero-sized view falls back to local.
        XCTAssertEqual(
            GlowCurtainMath.effectiveSafeAreaInsets(
                local: .zero,
                window: windowInsets,
                frameInWindow: .zero,
                windowBounds: windowBounds
            ),
            .zero
        )

        // startedAtTop commit threshold rules.
        XCTAssertTrue(GlowCurtainMath.shouldCommitOpen(offset: 20, velocity: 500, startedAtTop: true))
        XCTAssertFalse(GlowCurtainMath.shouldCommitOpen(offset: 20, velocity: 500, startedAtTop: false))
        XCTAssertFalse(GlowCurtainMath.shouldCommitOpen(offset: 75.9, velocity: 900, startedAtTop: false))
        XCTAssertTrue(GlowCurtainMath.shouldCommitOpen(offset: 76, velocity: 0, startedAtTop: false))

        // isAtTop 2.0 pt default tolerance.
        XCTAssertTrue(GlowCurtainMath.isAtTop(contentOffsetY: -166.0, adjustedTopInset: 168))
        XCTAssertFalse(GlowCurtainMath.isAtTop(contentOffsetY: -165.9, adjustedTopInset: 168))
    }

    // MARK: - Refactor AC2: Scroll handoff, reversal reset, control exclusions & re-grab

    @MainActor
    func testPullDownScrollHandoffReversalResetExclusionsAndRegrab() async throws {
        final class StubPanRecognizer: UIPanGestureRecognizer {
            var stubTranslation = CGPoint.zero
            var stubVelocity = CGPoint.zero
            override func translation(in view: UIView?) -> CGPoint { self.stubTranslation }
            override func velocity(in view: UIView?) -> CGPoint { self.stubVelocity }
        }
        final class StubTouch: UITouch {
            private weak var targetView: UIView?
            init(view: UIView?) {
                self.targetView = view
                super.init()
            }
            override var view: UIView? { self.targetView }
        }

        let stage = GlowStage(
            makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) },
            readyPollInterval: .milliseconds(1),
            snapshotPollInterval: .milliseconds(1),
            deliveryInterval: .zero
        )
        let curtain = GlowCurtainCoordinator(
            stage: stage,
            loadPreferences: { GlowPreferences() },
            sceneRewarmDebounce: .zero,
            openFallbackDelay: .milliseconds(40),
            dismissFallbackDelay: .milliseconds(40),
            waitForCommit: {}
        )
        curtain.isPullBlocked = false
        let metrics = GlowContainerMetrics(width: 402, height: 874, safeTop: 62, safeBottom: 34)
        curtain.syncEnvironment(GlowCurtainEnvironment(
            isGlowReady: false,
            isSceneActive: true,
            isBackground: false,
            isKeyScene: true,
            isShelfOpen: false,
            hasBlockingPresentation: false,
            bundle: nil,
            revision: nil,
            containerMetrics: metrics,
            isForegroundActiveForCommit: true
        ))

        let (window, priorKeyWindow) = self.makeKeyWindow()
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            priorKeyWindow?.makeKeyAndVisible()
        }

        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.contentInset = UIEdgeInsets(top: 168, left: 0, bottom: 0, right: 0)
        scrollView.contentSize = CGSize(width: 402, height: 1400)
        scrollView.contentOffset = CGPoint(x: 0, y: 40) // scrolled down 208 pt past top
        let probe = UIView()
        let toggle = UISwitch()
        let slider = UISlider()
        let tileButton = UIButton()
        scrollView.addSubview(probe)
        scrollView.addSubview(toggle)
        scrollView.addSubview(slider)
        scrollView.addSubview(tileButton)
        window.addSubview(scrollView)
        defer { scrollView.removeFromSuperview() }

        let bridge = GlowPullDownBridge.Coordinator(curtain: curtain)
        bridge.attachIfNeeded(from: probe)
        defer { bridge.detach() }

        let attachedPan = try XCTUnwrap(
            scrollView.gestureRecognizers?.compactMap { $0 as? UIPanGestureRecognizer }.first { $0 !== scrollView.panGestureRecognizer }
        )
        XCTAssertTrue(attachedPan.cancelsTouchesInView, "pull-down pan must cancel tile touches once dragging begins")

        // shouldReceive excludes UISwitch and UISlider but accepts normal buttons/views.
        XCTAssertFalse(bridge.gestureRecognizer(attachedPan, shouldReceive: StubTouch(view: toggle)))
        if let switchChild = toggle.subviews.first {
            XCTAssertFalse(bridge.gestureRecognizer(attachedPan, shouldReceive: StubTouch(view: switchChild)))
        }
        XCTAssertFalse(bridge.gestureRecognizer(attachedPan, shouldReceive: StubTouch(view: slider)))
        XCTAssertTrue(bridge.gestureRecognizer(attachedPan, shouldReceive: StubTouch(view: tileButton)))
        XCTAssertTrue(bridge.gestureRecognizer(attachedPan, shouldReceive: StubTouch(view: probe)))

        // shouldRecognizeSimultaneouslyWith: excludes UILongPress, includes scrollView pan + scrollView DelayedTouchesBegan.
        let longPress = UILongPressGestureRecognizer()
        scrollView.addGestureRecognizer(longPress)
        defer { scrollView.removeGestureRecognizer(longPress) }
        XCTAssertFalse(bridge.gestureRecognizer(attachedPan, shouldRecognizeSimultaneouslyWith: longPress))
        XCTAssertTrue(bridge.gestureRecognizer(attachedPan, shouldRecognizeSimultaneouslyWith: scrollView.panGestureRecognizer))
        let delayed = try XCTUnwrap(
            scrollView.gestureRecognizers?.first(where: { NSStringFromClass(type(of: $0)).contains("DelayedTouchesBegan") }),
            "expected UIScrollView DelayedTouchesBegan recognizer"
        )
        XCTAssertTrue(bridge.gestureRecognizer(attachedPan, shouldRecognizeSimultaneouslyWith: delayed))
        let foreignScroll = UIScrollView()
        XCTAssertFalse(bridge.gestureRecognizer(attachedPan, shouldRecognizeSimultaneouslyWith: foreignScroll.panGestureRecognizer))
        let foreignDelayed = try XCTUnwrap(
            foreignScroll.gestureRecognizers?.first(where: { NSStringFromClass(type(of: $0)).contains("DelayedTouchesBegan") }),
            "expected foreign UIScrollView DelayedTouchesBegan recognizer"
        )
        XCTAssertFalse(bridge.gestureRecognizer(attachedPan, shouldRecognizeSimultaneouslyWith: foreignDelayed))

        // gestureRecognizerShouldBegin succeeds while scrolled down and for the mixed-unit first sample.
        let fakePan = StubPanRecognizer()
        fakePan.stubTranslation = CGPoint(x: 0, y: 2.67)
        fakePan.stubVelocity = CGPoint(x: -46, y: 173)
        XCTAssertTrue(bridge.gestureRecognizerShouldBegin(fakePan))
        fakePan.stubTranslation = CGPoint(x: 60, y: 45)
        fakePan.stubVelocity = CGPoint(x: 200, y: 100)
        XCTAssertFalse(bridge.gestureRecognizerShouldBegin(fakePan))

        var commitCalls = 0
        curtain.onPullDownCommit = { _, _ in commitCalls += 1 }

        // Scrolled-down drag stopping before top does not peek.
        bridge.handlePanState(.began, translationY: 12, velocityY: 150)
        scrollView.contentOffset = CGPoint(x: 0, y: -100) // still 68 pt below top (-168)
        bridge.handlePanState(.changed, translationY: 140, velocityY: 200)
        bridge.handlePanState(.ended, translationY: 140, velocityY: 200)
        XCTAssertEqual(curtain.phase, .closed)
        XCTAssertEqual(commitCalls, 0)

        // Scrolled-down continuous handoff: reaches top at translationY=200, pulls 20 pt past top -> offset == 14 (not 214), cancels even with high velocity.
        scrollView.contentOffset = CGPoint(x: 0, y: 40)
        bridge.handlePanState(.began, translationY: 10, velocityY: 200)
        scrollView.contentOffset = CGPoint(x: 0, y: -168)
        bridge.handlePanState(.changed, translationY: 200, velocityY: 200)
        XCTAssertEqual(curtain.phase, .closed, "anchor frame at top has 0 delta")
        bridge.handlePanState(.changed, translationY: 220, velocityY: 600)
        XCTAssertEqual(curtain.phase, .peeking)
        XCTAssertEqual(curtain.offset, 14, accuracy: 0.01, "must subtract peekAnchorY=200 (20 - 6 deadzone = 14, not 214)")
        bridge.handlePanState(.ended, translationY: 220, velocityY: 600)
        XCTAssertEqual(commitCalls, 0, "scrolled-down handoff must not commit on velocity when pull < 76 pt")
        await self.waitUntil("short handoff peek settles") { curtain.phase == .closed }

        // Scrolled-down continuous handoff pulling >= 76 pt past top commits even at zero velocity.
        scrollView.contentOffset = CGPoint(x: 0, y: 40)
        bridge.handlePanState(.began, translationY: 10, velocityY: 200)
        scrollView.contentOffset = CGPoint(x: 0, y: -168)
        bridge.handlePanState(.changed, translationY: 200, velocityY: 200)
        bridge.handlePanState(.changed, translationY: 282, velocityY: 0) // delta = 82, pull = 76
        XCTAssertEqual(curtain.offset, 76, accuracy: 0.01)
        bridge.handlePanState(.ended, translationY: 282, velocityY: 0)
        XCTAssertEqual(commitCalls, 1)
        curtain.cancelPeek(usesCrossFade: true)

        // Scroll reversal reset: starts at top inside deadzone (startedAtTop=true), scrolls away (!atTop), returns at translationY=100 -> resets both peekAnchorY and startedAtTop.
        scrollView.contentOffset = CGPoint(x: 0, y: -168)
        bridge.handlePanState(.began, translationY: 3, velocityY: 20)
        scrollView.contentOffset = CGPoint(x: 0, y: -100)
        bridge.handlePanState(.changed, translationY: 30, velocityY: -50)
        scrollView.contentOffset = CGPoint(x: 0, y: -168)
        bridge.handlePanState(.changed, translationY: 100, velocityY: 150)
        XCTAssertEqual(curtain.phase, .closed, "reversal must re-anchor at 100 with zero jump")
        bridge.handlePanState(.changed, translationY: 120, velocityY: 600)
        XCTAssertEqual(curtain.phase, .peeking)
        XCTAssertEqual(curtain.offset, 14, accuracy: 0.01)
        bridge.handlePanState(.ended, translationY: 120, velocityY: 600)
        XCTAssertEqual(commitCalls, 1, "reversal must reset startedAtTop so < 76 pt high-velocity release does not commit")
        await self.waitUntil("reversal peek settles") { curtain.phase == .closed }

        // Fresh .began interrupts an in-flight cancelPeek and resumes peeking; externally cancelled active gesture still bails out across repeated .changed events.
        scrollView.contentOffset = CGPoint(x: 0, y: -168)
        bridge.handlePanState(.began, translationY: 30, velocityY: 50)
        XCTAssertEqual(curtain.phase, .peeking)
        curtain.cancelPeek(usesCrossFade: false)
        XCTAssertTrue(curtain.isCancellingPeek)
        // Active gesture sees external cancel and aborts across repeated .changed + .ended.
        bridge.handlePanState(.changed, translationY: 110, velocityY: 600)
        bridge.handlePanState(.changed, translationY: 140, velocityY: 600)
        bridge.handlePanState(.ended, translationY: 140, velocityY: 600)
        XCTAssertEqual(commitCalls, 1)
        // Now start a fresh peek, cancel it, and immediately interrupt with a fresh .began.
        await self.waitUntil("prior cancel settles") { curtain.phase == .closed }
        bridge.handlePanState(.began, translationY: 30, velocityY: 50)
        curtain.cancelPeek(usesCrossFade: false)
        XCTAssertTrue(curtain.isCancellingPeek)
        XCTAssertTrue(bridge.canBeginPull(in: scrollView))
        bridge.handlePanState(.began, translationY: 26, velocityY: 80)
        XCTAssertEqual(curtain.phase, .peeking)
        XCTAssertFalse(curtain.isCancellingPeek)
        XCTAssertEqual(curtain.offset, 20, accuracy: 0.01)
        curtain.cancelPeek(usesCrossFade: true)
    }

    // MARK: - Refactor AC3: Visibility/bleed, cancel-dismiss lifecycle, resize & hosted metrics

    @MainActor
    func testCurtainVisibilityBleedCancelDismissResizeAndHostedMetrics() async throws {
        let stage = GlowStage(
            makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) },
            readyPollInterval: .milliseconds(1),
            snapshotPollInterval: .milliseconds(1),
            deliveryInterval: .zero
        )
        let curtain = GlowCurtainCoordinator(
            stage: stage,
            loadPreferences: { GlowPreferences() },
            sceneRewarmDebounce: .zero,
            openFallbackDelay: .milliseconds(60),
            dismissFallbackDelay: .milliseconds(60),
            waitForCommit: {}
        )
        let metrics = GlowContainerMetrics(width: 402, height: 874, safeTop: 62, safeBottom: 34)
        let bundle = try self.makeBundle()
        let env = GlowCurtainEnvironment(
            isGlowReady: true,
            isSceneActive: true,
            isBackground: false,
            isKeyScene: true,
            isShelfOpen: false,
            hasBlockingPresentation: false,
            bundle: bundle,
            revision: UUID(),
            containerMetrics: metrics,
            isForegroundActiveForCommit: true
        )
        curtain.syncEnvironment(env)

        // At rest: not translated, not hidden, no edge.
        XCTAssertFalse(curtain.isCurtainTranslated(usesCrossFade: false))
        XCTAssertFalse(curtain.isCurtainTranslated(usesCrossFade: true))
        XCTAssertFalse(curtain.isHomeHiddenOffscreen)
        XCTAssertFalse(GlowCoverHost.shouldShowCurtainEdge(curtain: curtain, usesCrossFade: false))

        // Peek + cancelPeek keep isCurtainTranslated true until settled.
        curtain.beginPeek()
        curtain.updatePeek(offset: 40)
        XCTAssertTrue(curtain.isCurtainTranslated(usesCrossFade: false))
        XCTAssertFalse(curtain.isCurtainTranslated(usesCrossFade: true))
        curtain.cancelPeek(usesCrossFade: false)
        XCTAssertTrue(curtain.isCurtainTranslated(usesCrossFade: false))
        await self.waitUntil("cancelPeek settles") { curtain.phase == .closed }
        XCTAssertFalse(curtain.isCurtainTranslated(usesCrossFade: false))

        // commitOpen: frame 0 has isHomeHiddenOffscreen == false while !isCurtainCleared;
        // mid-open resize does not snap offset immediately and reconciles on markCleared().
        let id = UUID()
        curtain.commitOpen(id: id, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        XCTAssertFalse(curtain.isCurtainCleared)
        XCTAssertFalse(curtain.isHomeHiddenOffscreen, "must never blink Home invisible on frame 0 before isCurtainCleared")
        XCTAssertTrue(curtain.isCurtainTranslated(usesCrossFade: false))

        var resizedEnv = env
        resizedEnv.containerMetrics = GlowContainerMetrics(width: 874, height: 402, safeTop: 0, safeBottom: 21)
        curtain.syncEnvironment(resizedEnv)
        XCTAssertEqual(curtain.offset, 874, "mid-open resize must not abort open spring before markCleared")
        await self.waitUntil("open clears and reconciles resize") { curtain.isCurtainCleared }
        XCTAssertEqual(curtain.offset, 402, accuracy: 0.5, "markCleared must reconcile mid-open resize")
        XCTAssertTrue(curtain.isHomeHiddenOffscreen)

        // Restore portrait metrics while settled open -> snaps immediately.
        curtain.syncEnvironment(env)
        XCTAssertEqual(curtain.offset, 874, accuracy: 0.5)

        // cancelDismissSlide fast-paths when usesCrossFade == true or offset == containerHeight.
        curtain.cancelDismissSlide(velocity: 0, usesCrossFade: true)
        XCTAssertFalse(curtain.isCancellingDismissSlide)
        curtain.cancelDismissSlide(velocity: 0, usesCrossFade: false)
        XCTAssertFalse(curtain.isCancellingDismissSlide)

        // Interactive slide restores Home visibility; cancelDismissSlide keeps Home visible & edge on until settled.
        curtain.updateDismissSlide(progress: 0.80, usesCrossFade: false)
        XCTAssertFalse(curtain.isHomeHiddenOffscreen)
        XCTAssertTrue(GlowCoverHost.shouldShowCurtainEdge(curtain: curtain, usesCrossFade: false))
        curtain.cancelDismissSlide(velocity: 100, usesCrossFade: false)
        XCTAssertTrue(curtain.isCancellingDismissSlide)
        XCTAssertFalse(curtain.isHomeHiddenOffscreen)
        XCTAssertTrue(GlowCoverHost.shouldShowCurtainEdge(curtain: curtain, usesCrossFade: false))
        XCTAssertTrue(curtain.isCurtainTranslated(usesCrossFade: false))

        // Resize during isCancellingDismissSlide does not snap offset before settle.
        curtain.syncEnvironment(resizedEnv)
        XCTAssertNotEqual(curtain.offset, 402, "resize while cancelling dismiss slide must not snap offset mid-spring")
        await self.waitUntil("cancelDismissSlide settles") { !curtain.isCancellingDismissSlide }
        XCTAssertEqual(curtain.offset, 402, accuracy: 0.5)
        XCTAssertTrue(curtain.isHomeHiddenOffscreen)
        XCTAssertFalse(GlowCoverHost.shouldShowCurtainEdge(curtain: curtain, usesCrossFade: false))

        // Fresh updateDismissSlide interrupts in-flight cancelDismissSlide cleanly.
        curtain.syncEnvironment(env)
        curtain.updateDismissSlide(progress: 0.80, usesCrossFade: false)
        curtain.cancelDismissSlide(velocity: 0, usesCrossFade: false)
        XCTAssertTrue(curtain.isCancellingDismissSlide)
        curtain.updateDismissSlide(progress: 0.70, usesCrossFade: false)
        XCTAssertFalse(curtain.isCancellingDismissSlide)
        XCTAssertTrue(curtain.isInteractiveSlide)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(curtain.isInteractiveSlide, "stale cancelDismissSlide completion must not clear active slide")

        // beginDismiss clears isCancellingDismissSlide and keeps isCurtainTranslated true until .closed.
        curtain.cancelDismissSlide(velocity: 0, usesCrossFade: false)
        XCTAssertTrue(curtain.isCancellingDismissSlide)
        curtain.beginDismiss(
            id: id,
            reason: .interactive,
            velocity: -500,
            usesCrossFade: false,
            markCovered: {},
            waitForHidden: {},
            onClearPresentation: { _ in },
            onComplete: { _ in }
        )
        XCTAssertFalse(curtain.isCancellingDismissSlide)
        XCTAssertTrue(curtain.isCurtainTranslated(usesCrossFade: false))
        await self.waitUntil("dismiss completes") { curtain.phase == .closed }
        XCTAssertFalse(curtain.isCurtainTranslated(usesCrossFade: false))

        // Cold .zero -> non-zero size arrival during active open updates offset.
        var zeroEnv = env
        zeroEnv.containerMetrics = .zero
        curtain.syncEnvironment(zeroEnv)
        let coldID = UUID()
        curtain.commitOpen(id: coldID, mode: .voice, isShortcut: false, velocity: 0, usesCrossFade: false)
        XCTAssertEqual(curtain.offset, 0)
        curtain.syncEnvironment(env)
        XCTAssertEqual(curtain.offset, 874, accuracy: 0.5)
        curtain.completeDismissSynchronously(id: coldID)

        // Hosted GlowCoverHost inside a real UIWindow measures full-bleed window bounds (not safe-area-inset)
        // and flows safeAreaInsets to GlowUnderlayView.
        let root = try self.makeScratch()
        let (session, observer) = try self.makeSessionAndObserver(root: root)
        let confStore = JournalSendConfirmationStore.memory(initialRecord: nil, initialMarker: false)
        let store = PairingCredentialStore(confirmationStore: confStore, loadPairing: { nil }, savePairing: { _ in }, deletePairing: {})
        let config = AppConfig(confirmationStore: confStore, store: store)
        config.glowSession = session
        let pending = PendingGlowOpenState()
        let hostedCurtain = GlowCurtainCoordinator(
            stage: GlowStage(makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) }),
            loadPreferences: { GlowPreferences() },
            sceneRewarmDebounce: .zero,
            waitForCommit: {}
        )
        let model = GlowPullDownHostModel()
        let host = UIHostingController(
            rootView: GlowPullDownHostView(model: model, curtain: hostedCurtain)
                .environment(config)
                .environment(observer)
                .environment(pending)
                .environment(\.scenePhase, .active)
        )
        let teardown = await self.hostInFreshWindow(host)
        defer { teardown() }
        let windowBounds = try XCTUnwrap(host.view.window?.bounds)
        await self.waitUntil("hosted GlowCoverHost measures full window bounds") {
            abs(hostedCurtain.containerSize.width - windowBounds.width) < 1
                && abs(hostedCurtain.containerSize.height - windowBounds.height) < 1
        }
        XCTAssertEqual(hostedCurtain.containerSize.width, windowBounds.width, accuracy: 1)
        XCTAssertEqual(hostedCurtain.containerSize.height, windowBounds.height, accuracy: 1)

        // GlowUnderlayView applies coordinator safeAreaInsets so peekPill clears the top safe area.
        let underlay = GlowUnderlayView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        var reportedSafeArea: UIEdgeInsets?
        var reportedPillFrame: CGRect?
        underlay.onMetricsChanged = { safe, pill in
            reportedSafeArea = safe
            reportedPillFrame = pill
        }
        underlay.configure(
            stage: GlowStage(makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) }),
            stageVisible: false,
            showsNightGround: false,
            showsPeekPill: true,
            showsMutedPill: false,
            preferences: GlowPreferences(),
            safeAreaInsets: UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0),
            animateReveal: false
        )
        underlay.layoutSubviews()
        XCTAssertEqual(reportedSafeArea, UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0))
        let pillFrame = try XCTUnwrap(reportedPillFrame)
        XCTAssertGreaterThanOrEqual(pillFrame.minY, 62 + 12 - 0.5, "peekPill must sit below top safe area")
    }

    @MainActor
    func testEarlyDismissDuringAcquireAndVerifyAndTouchSurfacePreGlowingDismiss() async throws {
        let root = try self.makeScratch()
        let isolationRoot = root.appendingPathComponent("iso", isDirectory: true)
        try FileManager.default.createDirectory(at: isolationRoot, withIntermediateDirectories: true)
        let draftRoot = root.appendingPathComponent("drafts", isDirectory: true)
        let dummyDraft = draftRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dummyDraft, withIntermediateDirectories: true)

        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var started = false
            private var continuation: CheckedContinuation<Void, Never>?
            private var released = false
            var isStarted: Bool {
                self.lock.lock()
                defer { self.lock.unlock() }
                return self.started
            }
            func wait() async {
                await withCheckedContinuation { cont in
                    self.lock.lock()
                    self.started = true
                    if self.released {
                        self.lock.unlock()
                        cont.resume()
                    } else {
                        self.continuation = cont
                        self.lock.unlock()
                    }
                }
            }
            func release() {
                self.lock.lock()
                self.released = true
                let cont = self.continuation
                self.continuation = nil
                self.lock.unlock()
                cont?.resume()
            }
        }

        let recoveryGate = Gate()
        let suiteName = "glow-early-dismiss-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        self.addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let clock = MockObserverClock()
        let uploader = MobileSegmentUploader(
            store: MobileSegmentStore(rootURL: root.appendingPathComponent("obs", isDirectory: true)),
            clock: clock
        )
        let observer = ObserverManager(
            recorder: MockObserverRecorder(),
            mobileSegmentEngine: MobileSegmentEngine(uploader: uploader, clock: clock),
            journalEvents: uploader.journalEvents,
            clock: clock,
            liveActivity: MockObserverLiveActivity(),
            defaults: defaults
        )
        let mirror = TransferStatusMirror()
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: root.appendingPathComponent("spool", isDirectory: true)),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline")),
            statusMirror: mirror,
            maxConcurrent: 1,
            glowCapability: { _ in false }
        )
        let session = GlowSession(
            engine: engine,
            mirror: mirror,
            draftRoot: draftRoot,
            isolationRoot: isolationRoot,
            isEnabled: { true },
            enqueueDraft: { _, _ in
                await recoveryGate.wait()
            }
        )
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        let bundle = try self.makeBundle()
        library.seedUITest(bundle: bundle)
        let guideKey = library.guideKey
        defer { UserDefaults.standard.removeObject(forKey: guideKey) }
        library.guideSeen = true

        // Suspend recovery so session.acquire() holds owner and waits inside recover().
        session.recover()
        await self.waitUntil("recovery gate entered") { recoveryGate.isStarted }

        var dismissReasons: [GlowDismissReason] = []
        let ctrl1 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: GlowStage(makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) }),
            preferencesFile: root.appendingPathComponent("p1.json"),
            draftRoot: root.appendingPathComponent("d1", isDirectory: true),
            isCurtainCleared: true,
            dismissWithReason: { reason, _ in dismissReasons.append(reason) }
        )
        let teardown1 = await self.hostInFreshWindow(ctrl1)
        defer { teardown1() }
        // Dismissed before it owns the session, ctrl1 never acquires and has nothing to retire.
        await self.waitUntil("ctrl1 owns the session", timeout: .seconds(10)) { session.owner != nil }

        // Early interactive dismiss while acquire() is still suspended.
        ctrl1.end(reason: .interactive, velocity: -500)
        XCTAssertEqual(dismissReasons, [.interactive])
        XCTAssertFalse(ctrl1.isHidden)

        // Immediate concurrent second acquire must wait cleanly instead of failing immediately.
        let secondID = UUID()
        var secondAcquired: Bool?
        let secondTask = Task { @MainActor in
            secondAcquired = await session.acquire(secondID, observer: observer)
        }
        try? await Task.sleep(for: .milliseconds(25))
        XCTAssertNil(secondAcquired, "second acquire must wait for retiring early-dismissed owner")

        // Let first acquire finish: GlowIsolation stays active until markHidden() and reason is NOT upgraded to .deactivated.
        recoveryGate.release()
        let isolation = try GlowIsolation(root: isolationRoot)
        await self.waitUntil("isolation active after suspended acquire completes") {
            (try? isolation.excludes(Date())) == true
        }
        try? await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(dismissReasons, [.interactive], "must not upgrade early dismiss to synchronous .deactivated")
        XCTAssertNil(secondAcquired, "second acquire must still wait until first owner is hidden")
        XCTAssertEqual(try isolation.excludes(Date()), true, "GlowIsolation must remain active until markHidden()")

        // Now mark ctrl1 covered -> markHidden() -> isolation ends -> second acquire succeeds cleanly.
        ctrl1.markCovered()
        await secondTask.value
        XCTAssertEqual(secondAcquired, true, "second pull-down must succeed once retiring owner finishes")
        session.finish(secondID, capture: nil)
        await session.waitForFinish()
        teardown1()

        // Part B: Early dismiss during suspended verifyForOpen() releases cleanly without double-ending or openfailed issue.
        var verifyContinuation: CheckedContinuation<Bool, Never>?
        var verifyDismissReasons: [GlowDismissReason] = []
        let ctrlVerify = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            verifyForOpenOverride: {
                await withCheckedContinuation { verifyContinuation = $0 }
            },
            stage: GlowStage(makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) }),
            preferencesFile: root.appendingPathComponent("pv.json"),
            draftRoot: root.appendingPathComponent("dv", isDirectory: true),
            isCurtainCleared: true,
            dismissWithReason: { reason, _ in verifyDismissReasons.append(reason) }
        )
        let teardownV = await self.hostInFreshWindow(ctrlVerify)
        defer { teardownV() }
        await self.waitUntil("verifyForOpen entered") { verifyContinuation != nil }
        ctrlVerify.end(reason: .interactive, velocity: -400)
        verifyContinuation?.resume(returning: false)
        verifyContinuation = nil
        ctrlVerify.markCovered()
        await session.waitForFinish()
        XCTAssertEqual(verifyDismissReasons, [.interactive], "must not double-end after verifyForOpen")
        XCTAssertNil(session.issue, "early dismiss during verifyForOpen must not record openfailed")
        teardownV()

        // Part C: GlowTouchSurface pre-glowing swipe-up gating (curtain cleared + hidden bubble + no scene/pill leaks).
        var transports: [FakeGlowStageTransport] = []
        let touchStage = GlowStage(
            frame: CGRect(x: 0, y: 0, width: 402, height: 874),
            makeTransport: { _, scope, _, read in
                let t = FakeGlowStageTransport(scope: scope, read: read)
                t.autoReadyScene = .stars
                transports.append(t)
                return t
            },
            readyPollInterval: .milliseconds(2),
            snapshotPollInterval: .milliseconds(2),
            deliveryInterval: .zero
        )
        var slides: [CGFloat] = []
        var touchDismissReasons: [GlowDismissReason] = []
        let touchCtrl = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { .granted },
            cameraAuthorizationStatus: { .denied },
            sceneActiveOverride: { true },
            stage: touchStage,
            preferencesFile: root.appendingPathComponent("pt.json"),
            draftRoot: root.appendingPathComponent("dt", isDirectory: true),
            isCurtainCleared: false,
            onSlide: { slides.append($0) },
            dismissWithReason: { reason, _ in touchDismissReasons.append(reason) }
        )
        touchCtrl.loadViewIfNeeded()
        touchCtrl.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        touchCtrl.gestures.frame = touchCtrl.view.bounds
        touchCtrl.bubble.frame = CGRect(x: 250, y: 80, width: 120, height: 120)
        touchCtrl.bubble.isHidden = true
        XCTAssertFalse(touchCtrl.glowing)
        XCTAssertFalse(touchCtrl.isCurtainClearedForInteraction)

        // Before curtain clears, upward pan must NOT call onSlide.
        touchCtrl.gestures.handlePan(
            state: .began,
            touchDown: CGPoint(x: 200, y: 400),
            location: CGPoint(x: 200, y: 360),
            translation: CGPoint(x: 0, y: -40),
            velocity: CGPoint(x: 0, y: -500)
        )
        touchCtrl.gestures.handlePan(
            state: .ended,
            touchDown: CGPoint(x: 200, y: 400),
            location: CGPoint(x: 200, y: 200),
            translation: CGPoint(x: 0, y: -200),
            velocity: CGPoint(x: 0, y: -600)
        )
        XCTAssertTrue(slides.isEmpty, "must not start dismiss slide mid-open-spring before curtain clears")
        XCTAssertTrue(touchDismissReasons.isEmpty)

        // Once curtain clears (still !glowing), horizontal pan stays inactive (no scene pointer),
        // and upward pan even starting inside invisible bubble.frame initiates .sheet dismiss.
        touchCtrl.notifyCurtainCleared()
        let savedLocationBefore = touchCtrl.settings.location
        touchCtrl.gestures.handlePan(
            state: .began,
            touchDown: CGPoint(x: 280, y: 120),
            location: CGPoint(x: 340, y: 120),
            translation: CGPoint(x: 60, y: 0),
            velocity: CGPoint(x: 200, y: 0)
        )
        touchCtrl.gestures.handlePan(
            state: .ended,
            touchDown: CGPoint(x: 280, y: 120),
            location: CGPoint(x: 340, y: 120),
            translation: CGPoint(x: 60, y: 0),
            velocity: CGPoint(x: 200, y: 0)
        )
        XCTAssertTrue(slides.isEmpty)
        XCTAssertEqual(touchCtrl.settings.location, savedLocationBefore)

        touchCtrl.gestures.handlePan(
            state: .began,
            touchDown: CGPoint(x: 280, y: 120), // inside invisible bubble.frame
            location: CGPoint(x: 280, y: 100),
            translation: CGPoint(x: 0, y: -20),
            velocity: CGPoint(x: 0, y: -500)
        )
        touchCtrl.gestures.handlePan(
            state: .changed,
            touchDown: CGPoint(x: 280, y: 120),
            location: CGPoint(x: 280, y: -40),
            translation: CGPoint(x: 0, y: -160),
            velocity: CGPoint(x: 0, y: -500)
        )
        touchCtrl.gestures.handlePan(
            state: .ended,
            touchDown: CGPoint(x: 280, y: 120),
            location: CGPoint(x: 280, y: -120),
            translation: CGPoint(x: 0, y: -240),
            velocity: CGPoint(x: 0, y: -600)
        )
        XCTAssertFalse(slides.isEmpty, "upward pan inside invisible bubble must initiate .sheet dismiss")
        XCTAssertEqual(touchDismissReasons, [.interactive])
        XCTAssertEqual(touchCtrl.settings.location, savedLocationBefore, "invisible bubble must not drag pill")
    }

    @MainActor
    func testPostPermissionSettleAbsorbsTransientDeactivateBlipWithoutWeakeningRealDeactivateOrBackground() async throws {
        let root = try self.makeScratch()
        let (session, observer) = try self.makeSessionAndObserver(root: root)
        let library = GlowLibrary(cache: GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true)))
        let bundle = try self.makeBundle()
        library.seedUITest(bundle: bundle)
        let guideKey = library.guideKey
        defer { UserDefaults.standard.removeObject(forKey: guideKey) }
        library.guideSeen = true

        // 1. Two-prompt first-use where prompt 1 delivers a normal willDeactivate during requesting,
        // then prompt 2 returns before iOS 26's delayed willDeactivate -> didActivate blip.
        // The blip must keep Glow open; a subsequent deactivation after didActivate ends synchronously.
        var micStatus: AVAudioApplication.recordPermission = .undetermined
        var camStatus: AVAuthorizationStatus = .notDetermined
        var sceneActive = true
        var dismissReasons1: [GlowDismissReason] = []
        weak var ctrl1Ref: GlowController?
        let ctrl1 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { micStatus },
            requestMicPermission: {
                // Prompt 1 triggers a normal deactivation while requesting.
                sceneActive = false
                ctrl1Ref?.handleSceneWillDeactivate()
                micStatus = .granted
                sceneActive = true
                ctrl1Ref?.handleSceneDidActivate()
                return true
            },
            cameraAuthorizationStatus: { camStatus },
            requestCameraPermission: {
                // Prompt 2 returns while sceneActive is still true (delayed blip arrives after request ends).
                camStatus = .denied
                return false
            },
            sceneActiveOverride: { sceneActive },
            stage: GlowStage(makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) }),
            preferencesFile: root.appendingPathComponent("pp1.json"),
            draftRoot: root.appendingPathComponent("ppd1", isDirectory: true),
            dismissWithReason: { reason, _ in dismissReasons1.append(reason) }
        )
        ctrl1Ref = ctrl1
        let teardown1 = await self.hostInFreshWindow(ctrl1)
        defer { teardown1() }
        await self.waitUntil("ctrl1 starts active after two-prompt flow") { ctrl1.glowing }
        XCTAssertFalse(ctrl1.isFinished)

        // Delayed TCC alert dismissal blip on prompt 2: willDeactivate followed 50 ms later by didActivate.
        sceneActive = false
        ctrl1.handleSceneWillDeactivate()
        XCTAssertFalse(ctrl1.isFinished, "prompt-1 deactivate must not suppress prompt-2 post-permission settle guard")
        try? await Task.sleep(for: .milliseconds(50))
        sceneActive = true
        ctrl1.handleSceneDidActivate()
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(ctrl1.isFinished, "reactivation within settle window must keep Glow alive")
        XCTAssertTrue(dismissReasons1.isEmpty)

        // Subsequent real deactivation once settled ends synchronously.
        sceneActive = false
        ctrl1.handleSceneWillDeactivate()
        XCTAssertTrue(ctrl1.isFinished)
        XCTAssertEqual(dismissReasons1, [.deactivated])
        ctrl1.markCovered()
        await session.waitForFinish()
        teardown1()

        // 2. If the scene remains inactive after a post-permission willDeactivate, Glow ends with .deactivated.
        micStatus = .undetermined
        camStatus = .denied
        sceneActive = true
        var dismissReasons2: [GlowDismissReason] = []
        let ctrl2 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { micStatus },
            requestMicPermission: {
                micStatus = .granted
                return true
            },
            cameraAuthorizationStatus: { camStatus },
            sceneActiveOverride: { sceneActive },
            stage: GlowStage(makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) }),
            preferencesFile: root.appendingPathComponent("pp2.json"),
            draftRoot: root.appendingPathComponent("ppd2", isDirectory: true),
            dismissWithReason: { reason, _ in dismissReasons2.append(reason) }
        )
        let teardown2 = await self.hostInFreshWindow(ctrl2)
        defer { teardown2() }
        await self.waitUntil("ctrl2 starts active") { ctrl2.glowing }

        sceneActive = false
        ctrl2.handleSceneWillDeactivate()
        XCTAssertFalse(ctrl2.isFinished)
        await self.waitUntil("persistent inactivity ends Glow") { ctrl2.isFinished }
        XCTAssertEqual(dismissReasons2, [.deactivated])
        ctrl2.markCovered()
        await session.waitForFinish()
        teardown2()

        // 3. Backgrounding during the post-permission settle window still ends synchronously with .backgrounded.
        micStatus = .undetermined
        camStatus = .denied
        sceneActive = true
        var dismissReasons3: [GlowDismissReason] = []
        let ctrl3 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: false,
            recordPermission: { micStatus },
            requestMicPermission: {
                micStatus = .granted
                return true
            },
            cameraAuthorizationStatus: { camStatus },
            sceneActiveOverride: { sceneActive },
            stage: GlowStage(makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) }),
            preferencesFile: root.appendingPathComponent("pp3.json"),
            draftRoot: root.appendingPathComponent("ppd3", isDirectory: true),
            dismissWithReason: { reason, _ in dismissReasons3.append(reason) }
        )
        let teardown3 = await self.hostInFreshWindow(ctrl3)
        defer { teardown3() }
        await self.waitUntil("ctrl3 starts active") { ctrl3.glowing }
        let scene3 = try XCTUnwrap(ctrl3.view.window?.windowScene)
        sceneActive = false
        ctrl3.handleSceneWillDeactivate()
        XCTAssertFalse(ctrl3.isFinished)
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene3)
        XCTAssertTrue(ctrl3.isFinished, "didEnterBackground must end synchronously even inside settle window")
        XCTAssertEqual(dismissReasons3, [.backgrounded])
        await session.waitForFinish()
        teardown3()

        // 4. Sibling mid-session prompts in type(false) and reopenCamera() arm the same settle guard.
        micStatus = .undetermined
        camStatus = .notDetermined
        sceneActive = true
        var dismissReasons4: [GlowDismissReason] = []
        let ctrl4 = GlowController(
            session: session,
            library: library,
            observer: observer,
            initialTyping: true,
            recordPermission: { micStatus },
            requestMicPermission: {
                micStatus = .granted
                return true
            },
            cameraAuthorizationStatus: { camStatus },
            requestCameraPermission: {
                camStatus = .denied
                return false
            },
            sceneActiveOverride: { sceneActive },
            stage: GlowStage(makeTransport: { _, scope, _, read in GlowTestNoOpStageTransport(scope: scope, read: read) }),
            preferencesFile: root.appendingPathComponent("pp4.json"),
            draftRoot: root.appendingPathComponent("ppd4", isDirectory: true),
            dismissWithReason: { reason, _ in dismissReasons4.append(reason) }
        )
        ctrl4.settings.bubbleMuted = true
        let teardown4 = await self.hostInFreshWindow(ctrl4)
        defer { teardown4() }
        await self.waitUntil("ctrl4 starts active typing") { ctrl4.glowing && ctrl4.typing }

        ctrl4.type(false)
        await self.waitUntil("ctrl4 switched to voice") { !ctrl4.typing && !ctrl4.isRequestingPermission }
        sceneActive = false
        ctrl4.handleSceneWillDeactivate()
        XCTAssertFalse(ctrl4.isFinished, "type(false) prompt must arm post-permission settle guard")
        sceneActive = true
        ctrl4.handleSceneDidActivate()

        ctrl4.reopenCamera()
        await self.waitUntil("ctrl4 reopenCamera prompt finished") { camStatus == .denied && !ctrl4.isRequestingPermission }
        sceneActive = false
        ctrl4.handleSceneWillDeactivate()
        XCTAssertFalse(ctrl4.isFinished, "reopenCamera() prompt must arm post-permission settle guard")
        sceneActive = true
        ctrl4.handleSceneDidActivate()
        XCTAssertTrue(dismissReasons4.isEmpty)

        ctrl4.end(reason: .dismantle)
        await session.waitForFinish()
        teardown4()

        // 5. Early dismiss while a second acquire() is waiting on a prior session's finishing task
        // cancels the pending acquire before claiming owner so a third pull-down succeeds cleanly.
        let id0 = UUID()
        let acquired0 = await session.acquire(id0, observer: observer)
        XCTAssertTrue(acquired0)
        var hidden0Continuation: CheckedContinuation<Void, Never>?
        let hidden0Task = Task { @MainActor in
            await withCheckedContinuation { hidden0Continuation = $0 }
        }
        session.finish(id0, capture: nil, hidden: hidden0Task)
        await self.waitUntil("id0 finish entered hidden wait") { hidden0Continuation != nil }

        let id1 = UUID()
        var acquired1: Bool?
        let task1 = Task { @MainActor in
            acquired1 = await session.acquire(id1, observer: observer)
        }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(acquired1, "id1 must be waiting on id0.finishing")

        // Early dismiss id1 while it is still waiting on id0.finishing.
        session.noteEarlyDismiss(id1)

        // Third pull-down id2 arrives behind cancelled id1.
        let id2 = UUID()
        var acquired2: Bool?
        let task2 = Task { @MainActor in
            acquired2 = await session.acquire(id2, observer: observer)
        }
        try? await Task.sleep(for: .milliseconds(20))

        // Release id0's hidden task: id1 must abort cleanly (false) without claiming owner, and id2 must succeed (true).
        hidden0Continuation?.resume()
        hidden0Continuation = nil
        await task1.value
        await task2.value
        XCTAssertEqual(acquired1, false, "early-dismissed pending acquire must abort instead of claiming owner")
        XCTAssertEqual(acquired2, true, "following pull-down must claim session cleanly once prior finish completes")
        session.finish(id2, capture: nil)
        await session.waitForFinish()
    }
}
