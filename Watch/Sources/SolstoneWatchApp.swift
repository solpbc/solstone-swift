// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AppIntents
import SwiftUI
import WatchKit

@main
struct SolstoneWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate
    @State private var sessionModel: WatchSessionModel
    @State private var captureModel: WatchCaptureModel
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
            let model = WatchSessionModel(session: session, relaySender: nil)
            let pin = Self.facePinOverride
            let isReachable: Bool
            let presentation: WatchCaptureOwnerPresentation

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
                journalBuild: nil
            )
            if let data = try? JSONEncoder().encode(version) {
                model.journalVersion.receive(data, live: isReachable)
            }
            let captureModel = WatchCaptureModel(screenshotPresentation: presentation)
            Self.registerCaptureController(captureModel)
            self._sessionModel = State(initialValue: model)
            self._captureModel = State(initialValue: captureModel)
            self._backgroundTaskCoordinator = State(initialValue:
                WatchBackgroundTaskCoordinator(session: session, storageActor: nil)
            )
            return
        }
#endif
        let session = LiveWatchConnectivitySession()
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
            let sessionModel = WatchSessionModel(session: session, relaySender: relaySender)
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
            self._sessionModel = State(initialValue: sessionModel)
            self._captureModel = State(initialValue: captureModel)
        } catch {
            storageActor = nil
            let captureModel = WatchCaptureModel(initializationError: error)
            Self.registerCaptureController(captureModel)
            self._sessionModel = State(initialValue: WatchSessionModel(
                session: session,
                relaySender: nil
            ))
            self._captureModel = State(initialValue: captureModel)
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

    var body: some Scene {
        WindowGroup {
            WatchSunArcRoot(sessionModel: self.sessionModel, captureModel: self.captureModel)
        }
    }
}

/// The watch face (2026-10-29): the sun arc is always the background. Wrist up it is the dark
/// sun arc with the controls and details above it; wrist down (`isLuminanceReduced`) it is the
/// sun arc over black, and nothing else. `WatchSunArcBackground` stays mounted unconditionally
/// for the life of the scene, while `WatchHomeView` mounts only while wrist is up so Always On
/// has no hidden `ScrollView`, material, glass button, or second `TimelineView`. Session
/// activation and `scenePhase` transitions live on an unconditional zero-size observer sibling
/// so they keep their identity across wrist drops without invalidating the sun-arc background.
private struct WatchSunArcRoot: View {
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    let sessionModel: WatchSessionModel
    let captureModel: WatchCaptureModel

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
                WatchHomeView(model: self.sessionModel, captureModel: self.captureModel)
                    .transition(.identity)
            }
        }
        .transaction(value: mode.showsContent) { $0.animation = nil }
        .background {
            WatchSceneLifecycleObserver(
                sessionModel: self.sessionModel,
                captureModel: self.captureModel
            )
        }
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
                case .background:
                    self.captureModel.handleOwnerLeft()
                default:
                    break
                }
            }
    }
}
