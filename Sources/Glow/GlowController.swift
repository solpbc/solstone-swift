// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import SwiftUI
import UIKit

final class GlowCameraPane: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { self.layer as! AVCaptureVideoPreviewLayer }
}

final class GlowController: UIViewController, UITextViewDelegate {
    static weak var current: GlowController?
    let stage: GlowStage
    private let ownsStage: Bool
    private let stagedRevision: UUID?
    let bubble = UIView(), editor = UITextView(), gestures = GlowTouchSurface()
    let rearPane = GlowCameraPane(), frontPane = GlowCameraPane()
    private let cover = UIView()
    private let cameraButton = UIImageView(image: UIImage(systemName: "video.slash.fill"))
    private var guide: UIHostingController<GlowGuide>?
    private let guideSwipeDelegate = GlowGuideSwipeDelegate()
    private var draftAnchor: CGPoint?
    private var hovering = false
    private var alternateLens = false
    private var slidePosition: CGFloat = 1
    private var finished = false
    private var requesting = false
    var started = false
    private var voiceRunning = false
    private var micFailed = false
    private var forcedTyping = false
    private var camerasProbed = false
    private var revealed = false
    private var isCurtainCleared: Bool
    private var pendingKeyboardFocus = false
    private var isKeyboardVisible = false
    private var covered = false
    private var appeared = false
    private var acquired = false
    private var disappeared: CheckedContinuation<Void, Never>?
    private var hiddenObservers: [CheckedContinuation<Void, Never>] = []
    private var keyboardFallbackTask: Task<Void, Never>?
    private var pendingHiddenTask: Task<Void, Never>?
    private var observedDeactivateDuringRequest = false
    private var awaitingPostPermissionSettle = false
    private var postPermissionSettleTask: Task<Void, Never>?
    private var deferredDeactivateTask: Task<Void, Never>?
    private var hidden = false
    private var revision: UUID?
    private var capture: GlowCapture?
    private let id = UUID()
    private let session: GlowSession
    private let library: GlowLibrary
    private let observer: ObserverManager
    private let preferencesFile: URL?
    private let draftRoot: URL
    private let keyboardHideFallback: Duration
    private let dismissAction: () -> Void
    private let dismissWithReason: ((GlowDismissReason, CGFloat) -> Void)?
    private let onReady: (() -> Void)?
    private let onSlide: ((CGFloat) -> Void)?
    private let onCancelSlide: ((CGFloat) -> Void)?
    private let onBubbleVisibilityChanged: ((Bool) -> Void)?
    private let onGuideVisibilityChanged: ((Bool) -> Void)?
    private let onModeChanged: ((Bool) -> Void)?
    private let onStageVisible: (() -> Void)?
    private let onStageCover: (() -> Void)?
    private var initialTyping: Bool
    private let isShortcutLaunch: Bool
    private let recordPermission: @MainActor () -> AVAudioApplication.recordPermission
    private let requestMicPermission: @MainActor () async -> Bool
    private let cameraAuthorizationStatus: @MainActor () -> AVAuthorizationStatus
    private let requestCameraPermission: @MainActor () async -> Bool
    private let sceneActiveOverride: (@MainActor () -> Bool)?
    private let verifyForOpenOverride: (@MainActor () async -> Bool)?
    private enum PendingPermissionAction: Equatable {
        case switchToVoice
        case showMicDenied
        case reopenCamera
        case showCameraDenied
    }
    private var pendingPermissionAction: PendingPermissionAction?
    private var notice: UIHostingController<GlowNotice>?
    var settings: GlowPreferences
    /// `settings` as last read or saved here, so a save writes only what this glow changed.
    private var savedSettings: GlowPreferences
    var glowing = false, typing = false
    var backAvailable = false, faceAvailable = false
    var isFinished: Bool { self.finished }
    var isRequestingPermission: Bool { self.requesting }
    var isShowingGuide: Bool { self.guide != nil }
    var isCurtainClearedForInteraction: Bool { self.isCurtainCleared }
    var isHidden: Bool { self.hidden }
    var hasMountedCover: Bool { self.cover.superview != nil }
    private var isSceneActive: Bool {
        self.sceneActiveOverride?() ?? (self.view.window?.windowScene?.activationState == .foregroundActive)
    }
    var pill: PillGeometry {
        var area = view.safeAreaLayoutGuide.layoutFrame
        let keyboard = view.keyboardLayoutGuide.layoutFrame
        if area.intersects(keyboard), !keyboard.isEmpty {
            let upper = max(0, keyboard.minY - area.minY)
            let lower = max(0, area.maxY - keyboard.maxY)
            if lower > upper { area.origin.y = keyboard.maxY }
            area.size.height = max(upper, lower)
        }
        return PillGeometry(area: area.insetBy(dx: 12, dy: 12))
    }

    init(
        session: GlowSession,
        library: GlowLibrary,
        observer: ObserverManager,
        home: UIView? = nil,
        initialTyping: Bool = false,
        isShortcutLaunch: Bool = false,
        recordPermission: @escaping @MainActor () -> AVAudioApplication.recordPermission = { AVAudioApplication.shared.recordPermission },
        requestMicPermission: @escaping @MainActor () async -> Bool = { await AVAudioApplication.requestRecordPermission() },
        cameraAuthorizationStatus: @escaping @MainActor () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .video) },
        requestCameraPermission: @escaping @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .video) },
        sceneActiveOverride: (@MainActor () -> Bool)? = nil,
        verifyForOpenOverride: (@MainActor () async -> Bool)? = nil,
        onReady: (() -> Void)? = nil,
        stage: GlowStage? = nil,
        stagedRevision: UUID? = nil,
        preferencesFile: URL? = nil,
        draftRoot: URL = GlowDraft.root,
        isCurtainCleared: Bool = true,
        keyboardHideFallback: Duration = .milliseconds(800),
        onSlide: ((CGFloat) -> Void)? = nil,
        onCancelSlide: ((CGFloat) -> Void)? = nil,
        onBubbleVisibilityChanged: ((Bool) -> Void)? = nil,
        onGuideVisibilityChanged: ((Bool) -> Void)? = nil,
        onModeChanged: ((Bool) -> Void)? = nil,
        onStageVisible: (() -> Void)? = nil,
        onStageCover: (() -> Void)? = nil,
        dismissWithReason: ((GlowDismissReason, CGFloat) -> Void)? = nil,
        dismiss: @escaping () -> Void = {}
    ) {
        self.session = session
        self.library = library
        self.observer = observer
        self.stage = stage ?? GlowStage()
        self.ownsStage = stage == nil
        self.stagedRevision = stagedRevision
        self.preferencesFile = preferencesFile
        self.draftRoot = draftRoot
        self.isCurtainCleared = isCurtainCleared
        self.keyboardHideFallback = keyboardHideFallback
        let settings = GlowPreferences.load(from: preferencesFile)
        self.settings = settings
        self.savedSettings = settings
        self.initialTyping = initialTyping
        self.isShortcutLaunch = isShortcutLaunch
        self.recordPermission = recordPermission
        self.requestMicPermission = requestMicPermission
        self.cameraAuthorizationStatus = cameraAuthorizationStatus
        self.requestCameraPermission = requestCameraPermission
        self.sceneActiveOverride = sceneActiveOverride
        self.verifyForOpenOverride = verifyForOpenOverride
        self.onReady = onReady
        self.onSlide = onSlide
        self.onCancelSlide = onCancelSlide
        self.onBubbleVisibilityChanged = onBubbleVisibilityChanged
        self.onGuideVisibilityChanged = onGuideVisibilityChanged
        self.onModeChanged = onModeChanged
        self.onStageVisible = onStageVisible
        self.onStageCover = onStageCover
        self.dismissWithReason = dismissWithReason
        self.dismissAction = dismiss
        super.init(nibName: nil, bundle: nil)
        if self.ownsStage, let home {
            home.frame = self.cover.bounds
            home.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            self.cover.addSubview(home)
        }
    }

    required init?(coder: NSCoder) { nil }

    func save(reportError: Bool = true) {
        let merged = GlowPreferences.applying(
            changesFrom: self.savedSettings, to: self.settings, over: GlowPreferences.load(from: self.preferencesFile)
        )
        if merged.save(to: self.preferencesFile) {
            // This glow's own copy, not the merged one: what the settings page changed is no change of this glow's.
            self.savedSettings = self.settings
        } else if reportError {
            self.session.issue = AppStrings.ios_glow_settings_savefailed()
        }
    }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { self.glowing && !self.typing }
    override var canBecomeFirstResponder: Bool { (self.guide != nil || self.glowing) && !self.finished }
    override var keyCommands: [UIKeyCommand]? {
        var commands = [
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(endFromCommand)),
            UIKeyCommand(input: "w", modifierFlags: .command, action: #selector(endFromCommand)),
        ]
        if self.guide != nil && !self.finished {
            commands.append(UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(acceptGuide)))
        }
        return commands
    }
    override func accessibilityPerformEscape() -> Bool { self.end(); return true }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .clear
        self.view.accessibilityViewIsModal = true
        if self.ownsStage {
            self.stage.isUserInteractionEnabled = false
            self.view.addSubview(self.stage)
        }
        self.view.addSubview(self.editor)
        self.view.addSubview(self.bubble)
        self.bubble.clipsToBounds = true
        self.bubble.layer.borderColor = UIColor.white.withAlphaComponent(0.8).cgColor
        for pane in [self.rearPane, self.frontPane] {
            pane.clipsToBounds = true
            pane.preview.videoGravity = .resizeAspectFill
            self.bubble.addSubview(pane)
        }
        self.cameraButton.tintColor = .systemGray
        self.cameraButton.contentMode = .center
        self.bubble.addSubview(self.cameraButton)
        self.bubble.backgroundColor = UIColor(white: 0.05, alpha: 1)
        self.editor.textAlignment = .center
        self.editor.backgroundColor = .clear
        self.editor.font = .systemFont(ofSize: 27)
        self.editor.textColor = .white
        self.editor.tintColor = .white
        self.editor.autocorrectionType = .no
        self.editor.spellCheckingType = .no
        self.editor.smartQuotesType = .no
        self.editor.smartDashesType = .no
        self.editor.writingToolsBehavior = .none
        self.editor.inlinePredictionType = .no
        self.editor.delegate = self
        self.editor.accessibilityLabel = AppStrings.ios_glow_editor_placeholder_a11y()
        self.editor.isHidden = true
        self.bubble.isHidden = true
        self.view.addSubview(self.gestures)
        self.gestures.owner = self
        self.gestures.isMultipleTouchEnabled = true
        self.gestures.accessibilityIdentifier = "glow.surface"
        self.view.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        if self.ownsStage {
            self.cover.backgroundColor = .systemBackground
            self.view.addSubview(self.cover)
        } else {
            self.cover.isHidden = true
        }
        self.stage.onFailure = { [weak self] in
            guard let self, !self.finished else { return }
            self.session.issue = AppStrings.ios_glow_state_openfailed()
            self.end(reason: .failure)
        }
        self.stage.onCover = { [weak self] in
            guard let self, !self.finished else { return }
            if self.ownsStage {
                if self.started {
                    self.view.insertSubview(self.cover, aboveSubview: self.stage)
                }
                self.cover.isHidden = false
            } else {
                if !self.started { self.revealed = false }
                self.onStageCover?()
            }
        }
        // Our preview and editor use manual frames. Tie layout to the
        // keyboard guide even when an undocked keyboard moves in place.
        let keyboard = self.view.keyboardLayoutGuide
        keyboard.followsUndockedKeyboard = true
        let tracking = UILayoutGuide()
        self.view.addLayoutGuide(tracking)
        NSLayoutConstraint.activate([
            tracking.topAnchor.constraint(equalTo: keyboard.topAnchor),
            tracking.bottomAnchor.constraint(equalTo: keyboard.bottomAnchor),
            tracking.leadingAnchor.constraint(equalTo: keyboard.leadingAnchor),
            tracking.trailingAnchor.constraint(equalTo: keyboard.trailingAnchor)
        ])
        for name in [UIResponder.keyboardWillChangeFrameNotification,
                     UIResponder.keyboardDidChangeFrameNotification,
                     UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidHideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillShow(_:)),
                                               name: UIResponder.keyboardWillShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidShow(_:)),
                                               name: UIResponder.keyboardDidShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidHide),
                                               name: UIResponder.keyboardDidHideNotification, object: nil)
        self.stage.onVisible = { [weak self] in
            guard let self, !self.finished else { return }
            self.onStageVisible?()
            self.reveal()
        }
        if !self.ownsStage, self.stage.isVisible {
            Task { @MainActor [weak self] in
                guard let self, self.stage.isVisible, !self.finished else { return }
                self.onStageVisible?()
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)),
                                               name: AVAudioSession.interruptionNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !self.appeared else { return }
        self.appeared = true
        guard let scene = self.view.window?.windowScene else { self.end(reason: .dismantle); return }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(clockChanged), name: UIApplication.significantTimeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(inactive), name: UIScene.willDeactivateNotification, object: scene)
        center.addObserver(self, selector: #selector(handleDidEnterBackground), name: UIScene.didEnterBackgroundNotification, object: scene)
        center.addObserver(self, selector: #selector(sceneDidActivate), name: UIScene.didActivateNotification, object: scene)
        Task {
            guard !self.finished else { return }
            guard await self.session.acquire(self.id, observer: self.observer) else {
                if !self.finished, self.isShortcutLaunch, self.session.issue == nil {
                    self.session.issue = AppStrings.ios_glow_state_openfailed()
                }
                if !self.finished {
                    self.end(reason: .acquireFailed)
                }
                return
            }
            guard !self.finished else {
                self.session.finish(self.id, capture: nil, hidden: self.pendingHiddenTask)
                return
            }
            guard scene.activationState == .foregroundActive else {
                self.session.finish(self.id, capture: nil, hidden: self.pendingHiddenTask)
                self.end(reason: .deactivated)
                return
            }
            let verified: Bool = if let verifyForOpenOverride = self.verifyForOpenOverride {
                await verifyForOpenOverride()
            } else {
                await self.library.verifyForOpen()
            }
            guard !self.finished else {
                self.session.finish(self.id, capture: nil, hidden: self.pendingHiddenTask)
                return
            }
            guard verified else {
                self.session.issue = AppStrings.ios_glow_state_openfailed()
                self.end(reason: .acquireFailed)
                return
            }
            self.acquired = true
            Self.current = self
            self.onReady?()
            self.refresh()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        self.end(reason: .dismantle)
        super.viewWillDisappear(animated)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.markHidden()
    }

    @objc private func handleDidEnterBackground() {
        self.end(reason: .backgrounded)
        self.markHidden()
    }

    func markCovered() {
        guard !self.covered else { return }
        self.covered = true
        self.maybeResumeHidden()
        if !self.hidden, self.isKeyboardVisible {
            self.scheduleKeyboardHideFallback()
        }
    }

    private func maybeResumeHidden() {
        guard self.covered, !self.isKeyboardVisible else { return }
        self.markHidden()
    }

    private func scheduleKeyboardHideFallback() {
        self.keyboardFallbackTask?.cancel()
        let delay = self.keyboardHideFallback
        self.keyboardFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.markHidden()
        }
    }

    func markHidden() {
        self.keyboardFallbackTask?.cancel()
        self.keyboardFallbackTask = nil
        self.hidden = true
        if let waiter = self.disappeared {
            self.disappeared = nil
            waiter.resume()
        }
        if !self.hiddenObservers.isEmpty {
            let observers = self.hiddenObservers
            self.hiddenObservers.removeAll()
            for observer in observers {
                observer.resume()
            }
        }
    }

    func waitUntilHidden() async {
        if self.hidden { return }
        await withCheckedContinuation { continuation in
            self.hiddenObservers.append(continuation)
        }
    }

    func notifyCurtainCleared() {
        self.isCurtainCleared = true
        if self.pendingKeyboardFocus, self.glowing, self.typing, !self.finished, !self.requesting, self.guide == nil {
            self.pendingKeyboardFocus = false
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.editor.becomeFirstResponder()
            self.sendEdit(.caret)
        }
    }

    func refresh() {
        guard !self.finished, self.acquired, self.appeared, self.revision != self.library.revision else { return }
        guard let bundle = self.library.bundle else { self.end(reason: .unlinked); return }
        let isFirstRefresh = self.revision == nil
        self.revision = self.library.revision
        let targetScene = self.settings.scene ?? .stars
        self.updateState()
        if !self.ownsStage && isFirstRefresh && self.stage.isMounted
            && self.stage.currentScene == targetScene && self.stagedRevision == self.library.revision {
            self.stage.sendDictionary(bundle.words)
            self.stage.send(.lifecycle(.active))
            if self.stage.isVisible {
                self.reveal()
            }
        } else {
            self.stage.show(targetScene, bundle: bundle.preview)
            self.stage.sendDictionary(bundle.words)
            self.stage.send(.lifecycle(.active))
        }
    }

    private func reveal() {
        guard !self.finished, self.acquired else { return }
        self.revealed = true
        if self.ownsStage {
            self.cover.subviews.forEach { $0.removeFromSuperview() }
            self.cover.isHidden = true
        }
        if self.started { return }
        if self.library.guideSeen { self.request(); return }
        self.presentGuide()
    }

    func presentGuide() {
        guard !self.finished, self.guide == nil else { return }
        let guide = UIHostingController(rootView: GlowGuide(context: .firstUse, controls: self.settings) { [weak self] in
            self?.acceptGuide()
        })
        self.addChild(guide)
        guide.view.backgroundColor = .clear
        guide.view.frame = self.view.bounds
        guide.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.view.addSubview(guide.view)
        guide.didMove(toParent: self)
        self.guide = guide
        self.onGuideVisibilityChanged?(true)
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(endFromCommand))
        swipe.direction = .up
        swipe.delegate = self.guideSwipeDelegate
        guide.view.addGestureRecognizer(swipe)
        self.becomeFirstResponder()
    }

    @objc func acceptGuide() {
        guard let guide = self.guide, !self.finished else { return }
        self.guide = nil
        self.onGuideVisibilityChanged?(false)
        self.library.guideSeen = true
        guide.willMove(toParent: nil)
        guide.view.removeFromSuperview()
        guide.removeFromParent()
        self.request()
    }

    func request() {
        guard !self.requesting, !self.finished else { return }
        self.requesting = true
        Task {
            defer { self.requesting = false }
            var prompted = false
            if !self.initialTyping && self.recordPermission() == .undetermined {
                prompted = true
                self.observedDeactivateDuringRequest = false
                _ = await self.requestMicPermission()
            }
            guard !self.finished else { return }
            if !self.settings.bubbleMuted && self.cameraAuthorizationStatus() == .notDetermined {
                prompted = true
                self.observedDeactivateDuringRequest = false
                _ = await self.requestCameraPermission()
            }
            guard !self.finished else { return }
            if !self.initialTyping && self.recordPermission() == .undetermined {
                prompted = true
                self.observedDeactivateDuringRequest = false
                _ = await self.requestMicPermission()
            }
            guard !self.finished else { return }
            self.requesting = false
            self.armPostPermissionSettleIfNeeded(prompted: prompted)
            self.active()
        }
    }

    private func armPostPermissionSettleIfNeeded(prompted: Bool) {
        guard prompted && !self.observedDeactivateDuringRequest && self.isSceneActive else { return }
        self.armPostPermissionSettle()
    }

    private func armPostPermissionSettle() {
        self.awaitingPostPermissionSettle = true
        self.postPermissionSettleTask?.cancel()
        self.postPermissionSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.awaitingPostPermissionSettle = false
            self.postPermissionSettleTask = nil
        }
    }

    private func clearPostPermissionSettle() {
        self.awaitingPostPermissionSettle = false
        self.postPermissionSettleTask?.cancel()
        self.postPermissionSettleTask = nil
        self.deferredDeactivateTask?.cancel()
        self.deferredDeactivateTask = nil
    }

    @objc private func sceneDidActivate() {
        self.handleSceneDidActivate()
    }

    func handleSceneDidActivate() {
        self.clearPostPermissionSettle()
        guard !self.finished, !self.requesting, self.isSceneActive else { return }
        if self.started {
            if let action = self.pendingPermissionAction {
                self.pendingPermissionAction = nil
                switch action {
                case .switchToVoice:
                    if self.typing { self.type(false) }
                case .showMicDenied:
                    if self.typing { self.micDenied() }
                case .reopenCamera:
                    self.reopenCamera()
                case .showCameraDenied:
                    self.showCameraPermissionNotice()
                }
            }
            return
        }
        self.active()
    }

    func enterActiveForTesting(bundleRevision: UUID = UUID()) {
        self.loadViewIfNeeded()
        self.appeared = true
        self.acquired = true
        self.revision = bundleRevision
        self.revealed = true
        self.library.guideSeen = true
        self.active()
    }

    func updateStateForTesting() {
        self.loadViewIfNeeded()
        self.updateState()
    }

    func handleMicrophoneUnavailable(_ reason: GlowCapture.MicIssue) {
        guard self.glowing, !self.typing else { return }
        self.micFailed = true
        self.forcedTyping = true
        self.type(true, persist: false)
        let cameras = !self.settings.bubbleMuted && (self.faceAvailable || self.backAvailable)
        switch reason {
        case .missing:
            self.showNotice(cameras ? AppStrings.ios_glow_state_micselectedmissing_mobile() : AppStrings.ios_glow_state_micselectedmissing(), settings: false)
        case .unavailable:
            self.showNotice(cameras ? AppStrings.ios_glow_state_micunavailable_mobile() : AppStrings.ios_glow_state_micunavailable(), settings: false)
        case .disconnected:
            self.showNotice(AppStrings.ios_glow_state_miclost(), settings: false)
        }
    }

    private func focusEditorWhenReady() {
        if self.isCurtainCleared {
            self.pendingKeyboardFocus = false
            self.editor.becomeFirstResponder()
        } else {
            self.pendingKeyboardFocus = true
        }
    }

    @objc private func active() {
        guard self.acquired, !self.started, !self.finished, !self.requesting, self.guide == nil, self.library.guideSeen,
              self.revision != nil, self.revealed, self.isSceneActive,
              self.presentedViewController == nil else { return }
        let startTyping = self.initialTyping
        self.started = true
        self.glowing = true
        self.typing = startTyping
        self.voiceRunning = false
        self.micFailed = false
        self.forcedTyping = false
        self.camerasProbed = self.settings.bubbleMuted || self.cameraAuthorizationStatus() != .authorized
        self.editor.isHidden = !startTyping
        self.bubble.isHidden = false
        self.onBubbleVisibilityChanged?(true)
        self.onModeChanged?(startTyping)
        let capture = GlowCapture(
            rear: self.rearPane.preview, front: self.frontPane.preview, microphone: self.settings.microphone,
            draftRoot: self.draftRoot,
            level: { [weak self] rms in self?.meter(rms) },
            available: { [weak self] rear, front, alternate in
                guard let self, self.glowing else { return }
                self.camerasProbed = true
                self.backAvailable = rear
                self.faceAvailable = front
                self.alternateLens = alternate
                self.layoutFeeds()
                self.accessibility()
                if !rear && !front && self.cameraAuthorizationStatus() == .authorized {
                    self.showNotice(AppStrings.ios_glow_state_cameraunavailable(), settings: false)
                }
            },
            audible: { [weak self] in
                guard let self, self.glowing, !self.typing else { return }
                self.voiceRunning = true
                self.updateState()
            },
            unavailable: { [weak self] reason in
                self?.handleMicrophoneUnavailable(reason)
            },
            failure: { [weak self] message in
                self?.session.issue = message
                self?.end(reason: .failure)
            }
        )
        self.capture = capture
        capture.start(front: self.settings.cameras.primaryFront, split: self.settings.cameras.split, muted: self.settings.bubbleMuted, typing: startTyping)
        self.stage.send(.lifecycle(.active))
        self.layoutFeeds()
        if startTyping {
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.focusEditorWhenReady()
            self.sendEdit(.caret)
        } else if self.recordPermission() != .granted {
            self.forcedTyping = true
            self.type(true, persist: false)
            self.micDenied()
        }
        if !self.typing {
            self.becomeFirstResponder()
        }
        self.accessibility()
    }

    private func meter(_ rms: Float) {
        guard self.glowing, !self.typing else { return }
        let signal = max(0, (20 * log10(rms * self.settings.voiceSensitivity) + 56) / 38)
        let level = signal <= 0.65 ? signal : 1 - 0.35 * exp(-(signal - 0.65) / 0.35)
        self.stage.send(.voice(level))
    }

    @objc private func interrupted(_ note: Notification) {
        if self.started, (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue {
            self.end(reason: .interrupted)
        }
    }

    @objc private func clockChanged() { self.session.clockChanged(self.id) }

    @objc private func inactive() {
        self.handleSceneWillDeactivate()
    }

    func handleSceneWillDeactivate() {
        // `requesting` is strictly scoped to OS permission sheets; backgrounding and
        // audio interruptions still call `end()` unconditionally.
        if self.requesting {
            self.observedDeactivateDuringRequest = true
            return
        }
        // iOS 26 can deliver a brief (~150 ms) willDeactivate -> didActivate cycle
        // ~400 ms after an OS TCC permission request returns while the system alert
        // finishes dismissing. Confirm deactivation only if the scene stays inactive.
        if self.awaitingPostPermissionSettle {
            self.awaitingPostPermissionSettle = false
            self.postPermissionSettleTask?.cancel()
            self.postPermissionSettleTask = nil
            self.deferredDeactivateTask?.cancel()
            self.deferredDeactivateTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self, !self.finished else { return }
                self.deferredDeactivateTask = nil
                if !self.isSceneActive {
                    self.end(reason: .deactivated)
                }
            }
            return
        }
        self.end(reason: .deactivated)
    }

    @objc private func endFromCommand() {
        self.end(reason: .command, velocity: 0)
    }

    func end() {
        self.end(reason: .command, velocity: 0)
    }

    func end(reason: GlowDismissReason, velocity: CGFloat = 0) {
        if self.finished {
            if reason.isSynchronousExit {
                self.covered = true
                self.markHidden()
                self.dismissWithReason?(reason, velocity)
            }
            return
        }
        self.finished = true
        self.clearPostPermissionSettle()
        self.pendingPermissionAction = nil
        self.pendingKeyboardFocus = false
        self.revealed = false
        if Self.current === self { Self.current = nil }
        self.viewIfLoaded?.accessibilityViewIsModal = false
        self.guide?.view.isUserInteractionEnabled = false
        if self.started && !self.forcedTyping {
            let mode: GlowStartMode = self.typing ? .keyboard : .voice
            if self.settings.preferredMode != mode {
                self.settings.lastMode = mode
                self.save(reportError: reason != .backgrounded && reason != .deactivated)
            }
        }
        let wasAcquired = self.acquired
        self.acquired = false
        self.glowing = false
        self.capture?.stopAccepting()
        if self.ownsStage {
            self.cover.subviews.forEach { $0.removeFromSuperview() }
            self.cover.isHidden = false
            self.view.bringSubviewToFront(self.cover)
            self.stage.close()
        } else {
            self.stage.send(.lifecycle(.quiesced))
        }
        self.clearNotice()
        self.editor.resignFirstResponder()
        self.resignFirstResponder()
        self.editor.text = ""
        self.editor.undoManager?.removeAllActions()
        self.editor.isHidden = true
        // Stop input immediately. Release ReplayKit only once the opaque
        // Home sheet has committed over Glow and the system keyboard has left.
        let surface = self.viewIfLoaded
        let isForegroundActive = surface?.window?.windowScene?.activationState == .foregroundActive
        if reason.isSynchronousExit || !isForegroundActive {
            self.covered = true
            self.markHidden()
        }
        let hidden = Task { @MainActor in
            if !self.hidden, self.ownsStage, let surface, surface.window?.windowScene?.activationState == .foregroundActive {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    CATransaction.begin()
                    CATransaction.setCompletionBlock { done.resume() }
                    surface.layer.setNeedsDisplay()
                    CATransaction.commit()
                }
            }
            if !self.hidden {
                await withCheckedContinuation { self.disappeared = $0 }
            }
        }
        self.pendingHiddenTask = hidden
        if !wasAcquired {
            self.session.noteEarlyDismiss(self.id)
        }
        self.session.finish(self.id, capture: self.capture, hidden: hidden)
        self.capture = nil
        if let dismissWithReason = self.dismissWithReason {
            dismissWithReason(reason, velocity)
        } else {
            self.dismissAction()
        }
    }

    func pointer(_ point: CGPoint, active: Bool, isTouch: Bool = true) {
        self.stage.send(.pointer(point, active: active, tap: false, touch: isTouch))
    }

    func slide(to progress: CGFloat) {
        let clamped = min(1, max(0, progress))
        self.slidePosition = clamped
        self.onSlide?(clamped)
    }

    func finishSlide(entering: Bool, velocity: CGFloat, cancelled: Bool) {
        if GlowCurtainMath.shouldCommitDismiss(progress: self.slidePosition, velocity: velocity, cancelled: cancelled) {
            self.end(reason: .interactive, velocity: velocity)
        } else {
            self.slidePosition = 1
            self.onCancelSlide?(velocity)
        }
    }

    private func updateState() {
        let wantsTyping = self.started ? self.typing : self.initialTyping
        let showNight = GlowCurtainMath.showsNightGround(
            typing: wantsTyping,
            permission: self.recordPermission(),
            micFailed: self.micFailed
        )
        self.stage.send(.state(typing: showNight, pill: self.bubble.isHidden ? nil : self.bubble.frame,
                               safe: self.view.safeAreaInsets, keyboard: self.typing ? self.view.keyboardLayoutGuide.layoutFrame.height : 0,
                               voice: self.settings.voiceBrightness, keys: self.settings.keyboardBrightness,
                               reduced: UIAccessibility.isReduceMotionEnabled))
    }

    private func sendEdit(_ edit: GlowSignal.Edit) {
        let caret = self.editor.selectedTextRange.map { self.editor.convert(self.editor.caretRect(for: $0.end), to: self.view) }
        self.stage.send(.typing(edit, caret: edit == .clear ? nil : caret,
                                zone: edit == .clear ? .zero : self.editor.frame, hasText: edit != .clear && self.editor.hasText))
    }

    private func micDenied() {
        let cameraStatus = self.cameraAuthorizationStatus()
        if !self.settings.bubbleMuted && cameraStatus == .denied {
            self.showNotice(AppStrings.ios_glow_state_bothdenied())
        } else if self.settings.bubbleMuted || cameraStatus != .authorized {
            self.showNotice(AppStrings.ios_glow_state_micdenied_desktop())
        } else {
            self.showNotice(AppStrings.ios_glow_state_micdenied_mobile())
        }
    }

    private func showCameraPermissionNotice() {
        if self.cameraAuthorizationStatus() == .restricted {
            self.showNotice(AppStrings.ios_glow_settings_cameras_restricted(), settings: false)
        } else {
            self.showNotice(AppStrings.ios_glow_state_cameradeniedsheet())
        }
    }

    private func showNotice(_ message: String, settings: Bool = true) {
        self.clearNotice()
        let notice = UIHostingController(rootView: GlowNotice(message: message, settings: settings))
        self.addChild(notice)
        notice.view.backgroundColor = .clear
        self.view.addSubview(notice.view)
        notice.didMove(toParent: self)
        self.notice = notice
        self.layoutNotice()
        Task { [weak self, weak notice] in
            try? await Task.sleep(for: .seconds(6))
            if self?.notice === notice { self?.clearNotice() }
        }
    }

    func hitsNotice(_ point: CGPoint) -> Bool {
        self.notice?.view.frame.contains(point) == true && !self.bubble.frame.contains(point)
    }

    private func layoutNotice() {
        guard let notice else { return }
        let area = self.pill.area
        let capsule = self.bubble.frame.insetBy(dx: -10, dy: -10)
        let width = min(380, area.width)
        let fitting = notice.sizeThatFits(in: CGSize(width: width, height: area.height))
        var frame = CGRect(x: area.midX - width / 2, y: area.minY + 4, width: width, height: fitting.height)
        if frame.intersects(capsule) {
            if capsule.maxY + fitting.height <= area.maxY {
                frame.origin.y = capsule.maxY
            } else {
                let left = capsule.minX - area.minX
                let right = area.maxX - capsule.maxX
                let side = max(left, right)
                if side >= 155 {
                    frame.origin.x = left > right ? area.minX : capsule.maxX
                    frame.size.width = side
                    frame.size.height = notice.sizeThatFits(in: CGSize(width: side, height: area.height)).height
                }
            }
        }
        // In a very small split window the notice must never hide an active lens.
        if self.view.subviews.last === notice.view {
            self.view.insertSubview(notice.view, belowSubview: self.bubble)
        }
        notice.view.frame = frame
    }

    private func clearNotice() {
        self.notice?.view.removeFromSuperview()
        self.notice?.removeFromParent()
        self.notice = nil
    }

    private func accessibility() {
        let toggle = self.typing ? AppStrings.ios_glow_mode_voice_a11y() : AppStrings.ios_glow_mode_type_a11y()
        let camera = self.settings.bubbleMuted ? AppStrings.ios_glow_camera_reopen_a11y() : AppStrings.ios_glow_camera_close_a11y()
        let swap = self.backAvailable && self.faceAvailable ? (self.displayedCameras.split ? AppStrings.ios_glow_camera_single_a11y() : AppStrings.ios_glow_camera_split_a11y()) : AppStrings.ios_glow_camera_switch_a11y()
        self.gestures.isAccessibilityElement = true
        self.gestures.accessibilityLabel = AppStrings.ios_glow_settings_title()
        self.gestures.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: AppStrings.ios_glow_close_a11y()) { [weak self] _ in self?.end(); return true },
            UIAccessibilityCustomAction(name: toggle) { [weak self] _ in
                guard let self else { return false }
                self.type(!self.typing)
                return true
            },
            UIAccessibilityCustomAction(name: swap) { [weak self] _ in self?.tapCamera(topHalf: true); return true },
            UIAccessibilityCustomAction(name: camera) { [weak self] _ in
                guard let self else { return false }
                if self.settings.bubbleMuted { self.reopenCamera(); return true }
                self.settings.bubbleMuted = true
                self.syncFeeds()
                self.save()
                return true
            }
        ]
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        let active = gesture.state == .began || gesture.state == .changed
        hover(at:active ? gesture.location(in:view) : nil)
    }
    func hover(at point: CGPoint?) {
        guard let point, glowing, guide == nil,
              view.bounds.contains(point), !bubble.frame.contains(point) else {
            clearHover()
            return
        }
        hovering = true
        pointer(point,active:true,isTouch:false)
    }
    func clearHover() {
        guard hovering else { return }
        hovering = false
        pointer(.zero,active:false,isTouch:false)
    }

    func placeCaret(at point: CGPoint) {
        guard glowing else { return }
        if !editor.hasText {
            draftAnchor = CGPoint(x:point.x/max(1,view.bounds.width),y:point.y/max(1,view.bounds.height))
        }
        if !typing { type(true) }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        if editor.hasText, let position = editor.closestPosition(to:editor.convert(point,from:view)) {
            editor.selectedTextRange = editor.textRange(from:position,to:position)
        }
        if !editor.isFirstResponder { editor.becomeFirstResponder() }
        sendEdit(.caret)
    }

    func applyRequestedMode(typing: Bool) {
        guard !self.finished else { return }
        self.initialTyping = typing
        if typing, self.pendingPermissionAction == .switchToVoice || self.pendingPermissionAction == .showMicDenied {
            self.pendingPermissionAction = nil
        }
        if self.started && self.glowing {
            if self.typing != typing {
                self.type(typing)
            } else if typing && !self.editor.isFirstResponder {
                self.focusEditorWhenReady()
            }
        } else {
            self.onModeChanged?(typing)
            if self.isViewLoaded {
                self.updateState()
            }
        }
    }

    func type(_ enabled: Bool, persist: Bool = true) {
        guard self.glowing, !self.finished else { return }
        if enabled {
            if self.pendingPermissionAction == .switchToVoice || self.pendingPermissionAction == .showMicDenied {
                self.pendingPermissionAction = nil
            }
        } else {
            let permission = self.recordPermission()
            if permission == .undetermined {
                guard !self.requesting else { return }
                self.requesting = true
                self.observedDeactivateDuringRequest = false
                Task {
                    defer { self.requesting = false }
                    let granted = await self.requestMicPermission()
                    self.requesting = false
                    guard self.glowing, !self.finished, self.typing else { return }
                    if !self.isSceneActive {
                        self.pendingPermissionAction = granted ? .switchToVoice : .showMicDenied
                        return
                    }
                    self.armPostPermissionSettleIfNeeded(prompted: true)
                    if granted {
                        self.type(false)
                    } else {
                        self.micDenied()
                    }
                }
                return
            }
            if permission != .granted {
                self.micDenied()
                return
            }
            self.micFailed = false
        }
        typing = enabled
        if enabled {
            voiceRunning = false
        } else {
            pendingKeyboardFocus = false
        }
        if persist {
            self.forcedTyping = false
            let mode: GlowStartMode = enabled ? .keyboard : .voice
            if self.settings.lastMode != mode {
                self.settings.lastMode = mode
                self.save()
            }
        }
        self.onModeChanged?(enabled)
        capture?.edit(editor.text, typing: typing)
        editor.isHidden = !enabled
        accessibility()
        updateState()
        if enabled {
            self.focusEditorWhenReady()
        } else {
            editor.resignFirstResponder()
            self.becomeFirstResponder()
        }
        if !enabled { sendEdit(.clear) }
        view.setNeedsLayout()
    }
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        self.glowing && self.typing && self.capture?.beforeChange() == true
    }

    func textViewDidChange(_ textView: UITextView) {
        view.setNeedsLayout()
        guard glowing, typing else { return }
        view.layoutIfNeeded()
        clearNotice()
        capture?.edit(textView.text, typing: true)
        sendEdit(textView.hasText ? .key : .clear)
    }
    func textViewDidChangeSelection(_ textView: UITextView) {
        if glowing && typing { sendEdit(.caret) }
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if glowing && typing && scrollView === editor { sendEdit(.caret) }
    }
    @objc private func keyboardChanged() { view.setNeedsLayout() }
    @objc private func keyboardWillShow(_ note: Notification) {
        let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        if endFrame == nil || (endFrame?.height ?? 0) > 0 {
            self.isKeyboardVisible = true
        }
    }
    @objc private func keyboardDidShow(_ note: Notification) {
        let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        if endFrame == nil || (endFrame?.height ?? 0) > 0 {
            self.isKeyboardVisible = true
        }
    }
    @objc private func keyboardDidHide() {
        self.isKeyboardVisible = false
        self.maybeResumeHidden()
    }
    func resizePill(to width: CGFloat) {
        guard !settings.bubbleMuted else { return }
        if width < pill.minimum*0.79 {
            settings.bubbleMuted = true; settings.bubbleWidth = pill.minimum; syncFeeds()
        } else { settings.bubbleWidth = min(pill.maximum,max(pill.minimum,width)); layoutFeeds() }
    }
    var displayedCameras: PillCameras {
        if faceAvailable != backAvailable { return faceAvailable ? .front : .rear }
        return settings.cameras
    }
    func reopenCamera() {
        if self.cameraAuthorizationStatus() == .notDetermined {
            guard !self.requesting else { return }
            self.requesting = true
            self.observedDeactivateDuringRequest = false
            Task {
                defer { self.requesting = false }
                let granted = await self.requestCameraPermission()
                self.requesting = false
                guard self.glowing, !self.finished else { return }
                if !self.isSceneActive {
                    self.pendingPermissionAction = granted ? .reopenCamera : .showCameraDenied
                    return
                }
                self.armPostPermissionSettleIfNeeded(prompted: true)
                if granted { self.reopenCamera() }
                else { self.showCameraPermissionNotice() }
            }
            return
        }
        guard self.cameraAuthorizationStatus() == .authorized else {
            self.showCameraPermissionNotice()
            return
        }
        settings.cameraLayout = settings.cameras.primaryFront ? .front : .rear
        settings.bubbleMuted = false
        settings.bubbleWidth = pill.minimum
        syncFeeds()
        save()
    }
    func tapCamera(topHalf: Bool) {
        guard self.cameraAuthorizationStatus() == .authorized else {
            self.showCameraPermissionNotice()
            return
        }
        guard !settings.bubbleMuted, backAvailable || faceAvailable, alternateLens else { return }
        let previous = displayedCameras
        let dual = backAvailable && faceAvailable
        let next = previous.tapping(topHalf:topHalf,supportsDual:dual)
        layoutFeeds()
        settings.cameraLayout = next
        updateCapture()
        updateState()
        guard dual else { return }
        let height = bubble.bounds.height
        let cut: CGFloat = next.split ? height/2 : (topHalf ? height : 0)
        UIView.animate(withDuration:UIAccessibility.isReduceMotionEnabled ? 0 : 0.22,delay:0,
                       options:[.beginFromCurrentState,.allowUserInteraction,.curveEaseOut]) {
            self.arrangeCameras(topIsFront:previous.primaryFront,cut:cut)
        }
    }
    func syncFeeds() {
        updateCapture()
        layoutFeeds()
    }
    private func updateCapture() {
        capture?.cameras(front: settings.cameras.primaryFront, split: settings.cameras.split, muted: settings.bubbleMuted)
        accessibility()
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if self.ownsStage {
            cover.frame = view.bounds
            stage.frame = view.bounds
        }
        gestures.frame = view.bounds
        let b = view.bounds, safe = view.safeAreaInsets
        let keyboard = view.keyboardLayoutGuide.layoutFrame
        let inset = gestures.band + 4
        var top = max(inset,safe.top + 12), bottom = b.height-max(safe.bottom,inset)
        if typing && keyboard.intersects(CGRect(x:b.midX-max(44,min(540,b.width-2*inset))/2,y:top,width:max(44,min(540,b.width-2*inset)),height:bottom-top)) {
            if keyboard.minY-top >= bottom-keyboard.maxY { bottom = keyboard.minY } else { top = keyboard.maxY }
        }
        layoutFeeds()
        let limit = max(44,min(540,b.width-2*inset)), available = max(44,bottom-top)
        let desired = editor.sizeThatFits(CGSize(width:limit,height:.greatestFiniteMagnitude))
        // Grow the centered line from its tap, moving inward as it fills.
        let ink = editor.attributedText?.boundingRect(with:CGSize(width:limit,height:.greatestFiniteMagnitude),
            options:[.usesLineFragmentOrigin,.usesFontLeading],context:nil) ?? .zero
        let width = min(limit,max(56,ceil(ink.width)+2*editor.textContainer.lineFragmentPadding+4))
        let h = min(available,max(54,ceil(desired.height)))
        let targetX = draftAnchor.map { $0.x*b.width } ?? b.midX
        let targetY = draftAnchor.map { $0.y*b.height } ?? top+available/2
        let x = min(b.width-inset-width,max(inset,targetX-width/2))
        var y = min(top+available-h,max(top,targetY-24))
        let obstacle = bubble.frame.insetBy(dx:-8,dy:-8)
        if CGRect(x:x,y:y,width:width,height:h).intersects(obstacle) {
            if obstacle.maxY+h <= bottom { y = obstacle.maxY }
            else if obstacle.minY-h >= top { y = obstacle.minY-h }
        }
        editor.frame = CGRect(x:x,y:y,width:width,height:h)
        if glowing && typing { sendEdit(.caret) }
    }
    func layoutFeeds() {
        let available = backAvailable || faceAvailable
        let closed = settings.bubbleMuted || (self.camerasProbed && !available)
        let hasLiveFeed = available && !settings.bubbleMuted
        bubble.frame = pill.frame(width:settings.bubbleWidth,muted:closed,location:settings.location)
        bubble.layer.cornerRadius = bubble.bounds.width/2
        bubble.layer.borderWidth = closed ? 0 : 2.5
        cameraButton.frame = bubble.bounds
        cameraButton.isHidden = !closed
        layoutNotice()
        let layout = displayedCameras
        arrangeCameras(topIsFront:layout.primaryFront,cut:layout.split ? bubble.bounds.midY : bubble.bounds.height)
        frontPane.isHidden = !hasLiveFeed || !faceAvailable
        rearPane.isHidden = !hasLiveFeed || !backAvailable
        updateState()
    }
    private func arrangeCameras(topIsFront: Bool, cut: CGFloat) {
        let b = bubble.bounds
        let top = CGRect(x:0,y:0,width:b.width,height:cut)
        let bottom = CGRect(x:0,y:cut,width:b.width,height:b.height-cut)
        frontPane.frame = topIsFront ? top : bottom
        rearPane.frame = topIsFront ? bottom : top
    }
}

/// Prevents the first-use swipe-up dismissal recognizer from stealing upward flicks inside an
/// overflowing guide scroll view while keeping dismissal active when content fits or on
/// non-scrollable chrome.
private final class GlowGuideSwipeDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current = touch.view
        while let view = current {
            if let scrollView = view as? UIScrollView, scrollView.isScrollEnabled {
                let insets = scrollView.adjustedContentInset
                if scrollView.contentSize.height + insets.top + insets.bottom > scrollView.bounds.height + 1 {
                    return false
                }
            }
            current = view.superview
        }
        return true
    }
}
