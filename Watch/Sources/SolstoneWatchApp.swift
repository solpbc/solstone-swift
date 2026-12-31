// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import AVFoundation
import SwiftUI
import WatchKit

@main
struct SolstoneWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate
    @State private var sessionModel: WatchSessionModel
    @State private var captureModel: WatchCaptureModel
    @State private var glowController: WatchGlowController
    @State private var backgroundTaskCoordinator: WatchBackgroundTaskCoordinator

#if DEBUG && targetEnvironment(simulator)
    private static var sunArcDebugOverride: SunArcBackgroundDebugOverride? {
        SunArcBackgroundDebugScene.sceneOverride(for: ProcessInfo.processInfo.arguments)
    }

    static var facePinOverride: (presentation: WatchCaptureOwnerPresentation, isReachable: Bool)? {
        WatchFaceDebugScene.pin(from: ProcessInfo.processInfo.arguments)
    }

    private static var usesSimulatorPresentationSeed: Bool {
        ProcessInfo.processInfo.arguments.contains("--app-store-screenshots")
            || Self.sunArcDebugOverride != nil
            || ProcessInfo.processInfo.arguments.contains("--watch-glow-demo")
    }

    static var usesSimulatorSyntheticSession: Bool {
        Self.facePinOverride != nil || Self.usesSimulatorPresentationSeed
    }
#endif

    init() {
        let bootstrap = WatchSignpost.begin(.bootstrap)
        defer {
            WatchSignpost.end(bootstrap, fields: WatchSignpostFields(result: .completed))
        }
#if DEBUG && targetEnvironment(simulator)
        if Self.usesSimulatorSyntheticSession {
            let session = LiveWatchConnectivitySession(messageSend: { _, _ in })
            let glowWordsStore = WatchGlowWordsStore()
            let glowOutbox = WatchGlowOutbox(session: session)
            let syntheticDefaults = UserDefaults(suiteName: "app.solstone.swift.simulator-synthetic") ?? .standard
            syntheticDefaults.removeObject(forKey: "receivedJournalVersion")
            let model = WatchSessionModel(
                session: session,
                relaySender: nil,
                glowWordsStore: glowWordsStore,
                glowOutbox: glowOutbox,
                journalVersion: WatchJournalVersionState(defaults: syntheticDefaults)
            )
            let pin = Self.facePinOverride
            let isReachable: Bool
            let presentation: WatchCaptureOwnerPresentation
            let enableWatchGlowDemo = ProcessInfo.processInfo.arguments.contains("--watch-glow-demo")

            if let pin {
                isReachable = pin.isReachable
                presentation = pin.presentation
            } else {
                let saved = ProcessInfo.processInfo.arguments.contains("--screenshot-saved")
                isReachable = !saved
                presentation = WatchCaptureOwnerPresentation(
                    status: saved ? .off : .active,
                    queuedCount: saved ? 3 : 0,
                    handedOffCount: saved ? 0 : 2,
                    isSessionRunning: !saved,
                    sessionStartedAt: saved ? nil : Date().addingTimeInterval(-135),
                    lastVerifiedAudioAt: saved ? nil : Date()
                )
            }

            model.isReachable = isReachable
            let nonce = model.journalVersion.beginReachableSession()
            let version = WatchJournalVersionPayload(
                revision: 1,
                identity: "sample-journal",
                version: "2.0.0",
                current: isReachable,
                nonce: nonce,
                versionObservedAt: Date().timeIntervalSince1970,
                journalOS: nil,
                journalOSVersion: nil,
                journalArch: nil,
                journalBuild: nil,
                glowSupported: enableWatchGlowDemo ? true : nil,
                watchGlowSupported: enableWatchGlowDemo ? true : nil,
                glowScene: ProcessInfo.processInfo.arguments.contains("--watch-glow-scene-garden") ? "garden" : "stars"
            )
            if let data = try? JSONEncoder().encode(version) {
                model.journalVersion.receive(data, live: isReachable)
            }
            let captureModel = WatchCaptureModel(screenshotPresentation: presentation)
            Self.registerCaptureController(captureModel)
            let glowController: WatchGlowController
            if enableWatchGlowDemo {
                let args = ProcessInfo.processInfo.arguments
                if args.contains("--watch-glow-seed-words") {
                    Self.seedSimulatorDemoWords(into: glowWordsStore)
                }
                let denied = args.contains("--watch-glow-mic-denied")
                let demoRecorder = WatchGlowAudioRecorder(
                    outbox: glowOutbox,
                    audioSession: SimulatorWatchGlowAudioSession(),
                    pcmEngine: SimulatorWatchGlowPCMEngine(),
                    permissionStatus: { denied ? .denied : .granted },
                    requestPermission: { denied ? .denied : .granted }
                )
                glowController = WatchGlowController(
                    captureModel: captureModel,
                    wordsStore: glowWordsStore,
                    outbox: glowOutbox,
                    recorder: demoRecorder
                )
            } else {
                glowController = WatchGlowController(
                    captureModel: captureModel,
                    wordsStore: glowWordsStore,
                    outbox: glowOutbox
                )
            }
            self._sessionModel = State(initialValue: model)
            self._captureModel = State(initialValue: captureModel)
            self._glowController = State(initialValue: glowController)
            self._backgroundTaskCoordinator = State(initialValue:
                WatchBackgroundTaskCoordinator(session: session, storageActor: nil)
            )
            return
        }
#endif
        let session = LiveWatchConnectivitySession()
        let glowWordsStore = WatchGlowWordsStore()
        let glowOutbox = WatchGlowOutbox(session: session)
        _ = WatchGlowAudioRecorder.recoverAbandonedRecordings(outbox: glowOutbox)
        let storageActor: WatchCaptureStorageActor?
        do {
            let paths = try WatchCaptureStoragePaths()
            let fileWriter = FoundationWatchFileWriter()
            let actor = WatchCaptureStorageActor(
                paths: paths,
                fileWriter: fileWriter
            )
            storageActor = actor
            let relaySender = WatchRelaySender(
                paths: paths,
                storageActor: actor,
                session: session
            )
            let environmentProvider = LiveWatchRelayDiagnosticsEnvironmentProvider()
            let diagnosticsCollector = WatchRelayDiagnosticsCollector(
                paths: paths,
                storageActor: actor,
                session: session,
                environmentProvider: environmentProvider
            )
            let sessionModel = WatchSessionModel(
                session: session,
                relaySender: relaySender,
                glowWordsStore: glowWordsStore,
                glowOutbox: glowOutbox
            )
            let captureModel = WatchCaptureModel(
                paths: paths,
                storageActor: actor,
                relaySender: relaySender,
                session: session,
                diagnosticsCollector: diagnosticsCollector,
                environmentProvider: environmentProvider
            )
            sessionModel.onActivationRepublish = { [weak captureModel] in captureModel?.republishStatusOnActivation() }
            Self.registerCaptureController(captureModel)
            let glowController = WatchGlowController(
                captureModel: captureModel,
                wordsStore: glowWordsStore,
                outbox: glowOutbox
            )
            self._sessionModel = State(initialValue: sessionModel)
            self._captureModel = State(initialValue: captureModel)
            self._glowController = State(initialValue: glowController)
        } catch {
            storageActor = nil
            let captureModel = WatchCaptureModel(initializationError: error)
            Self.registerCaptureController(captureModel)
            let glowController = WatchGlowController(
                captureModel: captureModel,
                wordsStore: glowWordsStore,
                outbox: glowOutbox
            )
            self._sessionModel = State(initialValue: WatchSessionModel(
                session: session,
                relaySender: nil,
                glowWordsStore: glowWordsStore,
                glowOutbox: glowOutbox
            ))
            self._captureModel = State(initialValue: captureModel)
            self._glowController = State(initialValue: glowController)
        }
        let coordinator = WatchBackgroundTaskCoordinator(session: session, storageActor: storageActor)
        self._backgroundTaskCoordinator = State(initialValue: coordinator)
        self.appDelegate.session = session
        self.appDelegate.backgroundTaskCoordinator = coordinator
    }

    private static func registerCaptureController(_ captureModel: WatchCaptureModel) {
        AppDependencyManager.shared.add(dependency: captureModel as any WatchCaptureControlling)
        SolstoneWatchAppShortcuts.updateAppShortcutParameters()
    }

    /// The window's content. A view body always runs on the main actor.
    private struct RootContent: View {
        let app: SolstoneWatchApp

        var body: some View {
            self.app.rootContent.latinDigits()
        }
    }

    @ViewBuilder
    private var rootContent: some View {
        WatchGlowCurtain(
            controller: self.glowController,
            watchGlowSupported: self.sessionModel.journalVersion.watchGlowSupported
        ) { onOpenGlow, onShowGuide, onScrollPhaseChanged, onScrollOffsetChanged in
            WatchSunArcRoot(
                sessionModel: self.sessionModel,
                captureModel: self.captureModel,
                watchGlowSupported: self.sessionModel.journalVersion.watchGlowSupported,
                onOpenGlow: onOpenGlow,
                onShowGlowGuide: onShowGuide,
                onScrollPhaseChanged: onScrollPhaseChanged,
                onScrollOffsetChanged: onScrollOffsetChanged
            )
        }
        .background {
            WatchSceneLifecycleObserver(
                sessionModel: self.sessionModel,
                captureModel: self.captureModel,
                glowController: self.glowController
            )
        }
        .onChange(of: self.sessionModel.journalVersion.glowScene, initial: true) { _, picked in
            self.glowController.usePickedScene(picked)
        }
#if DEBUG && targetEnvironment(simulator)
        .task {
            let args = ProcessInfo.processInfo.arguments
            guard args.contains("--watch-glow-demo") else { return }
            UserDefaults.standard.removeObject(forKey: WatchGlowController.lastModeKey)
            if args.contains("--watch-glow-guide") || args.contains("--watch-glow-reset-guide") {
                self.glowController.guideSeen = false
            } else if args.contains("--watch-glow-open") || args.contains("--watch-glow-tap") || args.contains("--watch-glow-tap-people") {
                self.glowController.guideSeen = true
            }
            if args.contains("--watch-glow-guide") {
                try? await Task.sleep(for: .milliseconds(350))
                self.glowController.openFromHome()
            } else if args.contains("--watch-glow-open") || args.contains("--watch-glow-tap") || args.contains("--watch-glow-tap-people") {
                try? await Task.sleep(for: .milliseconds(350))
                self.glowController.openFromHome()
                if args.contains("--watch-glow-tap") || args.contains("--watch-glow-tap-people") {
                    try? await Task.sleep(for: .milliseconds(450))
                    self.glowController.enterTapMode()
                    if args.contains("--watch-glow-tap-people") {
                        if let moment = self.glowController.taps.choices.first(where: { $0.canonicalID == "moment" }) {
                            _ = self.glowController.taps.choose(moment)
                        }
                        if let withPeople = self.glowController.taps.choices.first(where: { $0.sourceChoice?.dyn == "people" }) {
                            _ = self.glowController.taps.choose(withPeople)
                        }
                    }
                }
            }
        }
#endif
    }

    var body: some Scene {
        // SwiftUI can evaluate a window's content closure on its render thread, where main-actor
        // code traps. `@Sendable` keeps the closure off the main actor, and it only hands back a
        // value built here; `RootContent` reads the app's state.
        let root = RootContent(app: self)
        WindowGroup { @Sendable in
            root
        }
    }
}

/// The watch face (2026-10-29): the sun arc is always the background. Wrist up it is the dark
/// sun arc with the controls and details above it; wrist down (`isLuminanceReduced`) it is the
/// sun arc over black, and nothing else. `WatchSunArcBackground` stays mounted unconditionally
/// for the life of the scene, while `WatchHomeView` mounts only while wrist is up so Always On
/// has no hidden `ScrollView`, material, glass button, or second `TimelineView`. Session
/// activation and `scenePhase` transitions live on an unconditional zero-size observer sibling
/// outside `WatchGlowCurtain` so they keep their identity across wrist drops and Glow sessions.
private struct WatchSunArcRoot: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    let sessionModel: WatchSessionModel
    let captureModel: WatchCaptureModel
    let watchGlowSupported: Bool
    let onOpenGlow: () -> Void
    let onShowGlowGuide: () -> Void
    let onScrollPhaseChanged: (WatchHomeScrollPhase, CGFloat) -> Void
    let onScrollOffsetChanged: (CGFloat) -> Void

#if DEBUG && targetEnvironment(simulator)
    private var isWristDown: Bool {
        WatchFaceDebugScene.isWristDown(from: ProcessInfo.processInfo.arguments)
    }

    private var effectiveLuminanceReduced: Bool {
        self.isLuminanceReduced || self.isWristDown
    }

    private static var sunArcDebugOverride: SunArcBackgroundDebugOverride? {
        SunArcBackgroundDebugScene.sceneOverride(for: ProcessInfo.processInfo.arguments)
    }
#else
    private var effectiveLuminanceReduced: Bool {
        self.isLuminanceReduced
    }
#endif

    var body: some View {
        let mode = WatchFaceMode(luminanceReduced: self.effectiveLuminanceReduced)
        let face = ZStack {
            self.sunArc(blackGround: mode.blackGround)
            if mode.showsContent {
                WatchHomeView(
                    model: self.sessionModel,
                    captureModel: self.captureModel,
                    watchGlowSupported: self.watchGlowSupported,
                    onOpenGlow: self.onOpenGlow,
                    onShowGlowGuide: self.onShowGlowGuide,
                    onScrollPhaseChanged: self.onScrollPhaseChanged,
                    onScrollOffsetChanged: self.onScrollOffsetChanged
                )
                .transition(.identity)
            }
        }
        .transaction(value: mode.showsContent) { $0.animation = nil }
#if DEBUG && targetEnvironment(simulator)
        if self.isWristDown {
            face.environment(\.isLuminanceReduced, true)
        } else {
            face
        }
#else
        face
#endif
    }

    /// The background: the dark sun arc wrist up, the sun arc over black wrist down.
    private func sunArc(blackGround: Bool) -> some View {
#if DEBUG && targetEnvironment(simulator)
        WatchSunArcBackground(
            palette: SunArcGroundPalette(),
            presentationCoordinate: self.captureModel.sunArcPresentationCoordinate,
            debugOverride: Self.sunArcDebugOverride,
            blackGround: blackGround
        )
#else
        WatchSunArcBackground(
            palette: SunArcGroundPalette(),
            presentationCoordinate: self.captureModel.sunArcPresentationCoordinate,
            blackGround: blackGround
        )
#endif
    }
}

/// Owns session activation and foreground/background transitions unconditionally so `WatchHomeView`
/// can unmount during Always On without dropping `.task` or `handleOwnerLeft()`, and without
/// subscribing `WatchSunArcRoot` or `WatchSunArcBackground` to `scenePhase`.
private struct WatchSceneLifecycleObserver: View {
    @Environment(\.scenePhase) private var scenePhase
    let sessionModel: WatchSessionModel
    let captureModel: WatchCaptureModel
    let glowController: WatchGlowController

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task {
#if DEBUG && targetEnvironment(simulator)
                if SolstoneWatchApp.usesSimulatorSyntheticSession { return }
#endif
                self.sessionModel.activate()
            }
            .onChange(of: self.scenePhase) { _, newPhase in
                switch newPhase {
                case .active:
                    self.captureModel.handleOwnerVisibleRaise()
                    self.sessionModel.handleForegroundActive()
                    self.glowController.retryUnsavedVoice()
                case .background:
                    self.captureModel.handleOwnerLeft()
                default:
                    break
                }
            }
    }
}

#if DEBUG && targetEnvironment(simulator)
private extension SolstoneWatchApp {
    static func seedSimulatorDemoWords(into store: WatchGlowWordsStore) {
        let rev = "cb746174c6d42978cfc1a322230c055f7c2dd4b4642e23fdde3c22b3bbdfb917"
        guard let payload = try? GlowTypedWordsPayload(
            rev: rev,
            words: [
                GlowTypedWord(word: "maya", kind: .person, display: "Maya"),
                GlowTypedWord(word: "nora", kind: .person, display: "Nora"),
                GlowTypedWord(word: "santa fe", kind: .place, display: "Santa Fe"),
                GlowTypedWord(word: "pottery", kind: .project, display: "Pottery"),
            ]
        ), let bytes = try? GlowTypedWordsBinaryCodec.encode(payload) else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-glow-demo-words-\(UUID().uuidString).sgw")
        try? bytes.write(to: tmp)
        _ = store.receiveFile(at: tmp)
    }
}

@MainActor
private final class SimulatorWatchGlowAudioSession: WatchAudioSessionControlling {
    var hasSuitableInput: Bool { true }
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {}
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {}
}

@MainActor
private final class SimulatorWatchGlowPCMEngine: WatchGlowPCMInputEngine {
    private var timerTask: Task<Void, Never>?

    func start(onBuffer: @escaping @Sendable (_ pcm16kMono: Data, _ rms: Float) -> Void) throws {
        self.stop()
        self.timerTask = Task {
            var step = 0
            let silenceChunk = Data(count: 1_280) // 40 ms @ 16 kHz Int16
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled else { return }
                let phase = Double(step) * 0.24
                let rms = Float(max(0.05, 0.14 + 0.16 * abs(sin(phase)) + (step % 11 == 0 ? 0.12 : 0.0)))
                onBuffer(silenceChunk, rms)
                step += 1
            }
        }
    }

    func stop() {
        self.timerTask?.cancel()
        self.timerTask = nil
    }
}
#endif
