// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@preconcurrency import AVFoundation
import Accelerate
import CoreImage
import Foundation

/// Only the serial capture queue mutates the draft and the AV sessions. The lock
/// closes admission synchronously on a UI transition, including during startRunning.
nonisolated final class GlowCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.solstone.glow.capture", qos: .userInitiated)
    private let lock = NSLock()
    private var open = false
    private var voiceSince: Double?
    private var cameraSince: [GlowWire.Kind: Double] = [:]
    private var closed: Double?
    private var cameraGeneration: UInt64 = 0
    private var origin = 0.0
    private var draft: GlowDraft?
    private var fence: GlowDraft?
    private var writingVersion: UUID?
    private var video: AVCaptureSession?
    private var audio: AVAudioEngine?
    private var lenses: [ObjectIdentifier: GlowWire.Kind] = [:]
    private var bins: [GlowWire.Kind: Int] = [:]
    private var rotations: [NSKeyValueObservation] = []
    private var coordinators: [AVCaptureDevice.RotationCoordinator] = []
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let rear: AVCaptureVideoPreviewLayer
    private let front: AVCaptureVideoPreviewLayer
    private let preferredMic: String?
    private let level: @MainActor @Sendable (Float) -> Void
    private let available: @MainActor @Sendable (Bool, Bool, Bool) -> Void
    private let audible: @MainActor @Sendable () -> Void
    nonisolated enum MicIssue: Sendable { case missing, unavailable, disconnected }
    private let unavailable: @MainActor @Sendable (MicIssue) -> Void
    private var routeObserver: NSObjectProtocol?
    private let failure: @MainActor @Sendable (String) -> Void
    private let draftRoot: URL
    private var audioStartAttempts = 0

    var isVoiceOpen: Bool { self.lock.withLock { self.voiceSince != nil } }
    var audioStartAttemptCount: Int { self.lock.withLock { self.audioStartAttempts } }
    var hasAudioEngine: Bool { self.queue.sync { self.audio != nil } }

    init(rear: AVCaptureVideoPreviewLayer, front: AVCaptureVideoPreviewLayer, microphone: String?,
         draftRoot: URL = GlowDraft.root,
         level: @escaping @MainActor @Sendable (Float) -> Void,
         available: @escaping @MainActor @Sendable (Bool, Bool, Bool) -> Void,
         audible: @escaping @MainActor @Sendable () -> Void,
         unavailable: @escaping @MainActor @Sendable (MicIssue) -> Void,
         failure: @escaping @MainActor @Sendable (String) -> Void) {
        self.rear = rear
        self.front = front
        self.preferredMic = microphone
        self.draftRoot = draftRoot
        self.level = level
        self.available = available
        self.audible = audible
        self.unavailable = unavailable
        self.failure = failure
    }

    private static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    @MainActor
    func start(front: Bool, split: Bool, muted: Bool, typing: Bool = false) {
        if !typing { PlayingClip.giveWay() }
        let start = Self.now
        let date = Date()
        self.lock.withLock {
            self.open = true
            self.voiceSince = typing ? nil : start
        }
        self.queue.async {
            self.origin = start
            do {
                self.draft = try GlowDraft(id: UUID(), opened: date, root: self.draftRoot)
                self.lock.withLock { self.fence = self.draft }
                if typing {
                    try self.draft?.edit(text: "", typing: true, at: 0, version: nil)
                } else {
                    self.startAudio()
                }
            } catch { self.fail(error) }
        }
        self.cameras(front: front, split: split, muted: muted)
    }

    static func saveNotice(_ error: Error) -> String {
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace ||
           (error as? POSIXError)?.code == .ENOSPC ||
           (underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOSPC)) {
            return AppStrings.ios_glow_state_savefailed_storagefull()
        }
        return AppStrings.ios_glow_state_savefailed_generic()
    }

    private func fail(_ error: Error) {
        let notice = Self.saveNotice(error)
        Task { @MainActor [failure] in failure(notice) }
    }

    func beforeChange() -> Bool {
        do {
            return try self.lock.withLock {
                guard self.open, let fence = self.fence else { return false }
                let version = UUID()
                try fence.invalidate(version)
                self.writingVersion = version
                return true
            }
        } catch {
            self.fail(error)
            return false
        }
    }

    @MainActor
    func edit(_ text: String, typing: Bool) {
        if !typing { PlayingClip.giveWay() }
        self.lock.withLock {
            guard self.open else { return }
            let now = Self.now
            let version = self.writingVersion
            let changed = typing != (self.voiceSince == nil)
            if changed { self.voiceSince = typing ? nil : now }
            self.queue.async {
                if typing && changed { self.stopAudio() }
                do {
                    try self.draft?.edit(text: text, typing: typing, at: self.elapsed(now), version: version)
                    if !typing && changed { self.startAudio() }
                } catch { self.fail(error) }
            }
        }
    }

    static func admittedFrames(generation: Double, current: Double?, count: Int, start: Double, through: Double) -> Int {
        guard current == generation else { return 0 }
        return self.eligibleFrames(count: count, start: start, opened: generation, through: through)
    }

    private func elapsed(_ instant: Double) -> Int {
        Int(max(0, instant - self.origin) * 1000)
    }

    func stopAccepting() {
        self.lock.withLock {
            if self.closed == nil { self.closed = Self.now }
            self.open = false
            self.cameraGeneration &+= 1
            self.voiceSince = nil
            self.cameraSince.removeAll()
        }
    }

    func finish() async throws -> GlowDraft? {
        self.stopAccepting()
        let end = self.lock.withLock { self.closed ?? Self.now }
        return try await withCheckedThrowingContinuation { continuation in
            self.queue.async {
                self.stopAudio()
                self.stopVideo()
                do {
                    let ms = self.elapsed(end)
                    try self.draft?.close(at: ms)
                    continuation.resume(returning: self.draft)
                    self.draft = nil
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func stopAudio() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        self.routeObserver = nil
        guard let audio else { return }
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
        self.audio = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func microphoneFailed(_ generation: Double, _ issue: MicIssue = .unavailable) {
        Task { @MainActor [unavailable] in
            guard self.lock.withLock({ self.voiceSince == generation }) else { return }
            unavailable(issue)
        }
    }

    static func eligibleFrames(count: Int, start: Double, opened: Double, through: Double) -> Int {
        guard count > 0, start.isFinite, start >= opened, through.isFinite, through > start else { return 0 }
        return Int(min(Double(count), (through - start) * 16000))
    }

    private func startAudio() {
        self.lock.withLock { self.audioStartAttempts += 1 }
        guard let generation = self.lock.withLock({ self.voiceSince }), self.audio == nil,
              AVAudioApplication.shared.recordPermission == .granted else { return }
        let engine = AVAudioEngine()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            if let preferredMic {
                guard let input = session.availableInputs?.first(where: { $0.uid == preferredMic }) else {
                    throw URLError(.resourceUnavailable)
                }
                try session.setPreferredInput(input)
            }
            guard let route = session.currentRoute.inputs.first?.uid,
                  self.preferredMic == nil || self.preferredMic == route else { throw URLError(.resourceUnavailable) }
            self.routeObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: session, queue: nil
            ) { [weak self] _ in
                guard let self, AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid != route else { return }
                self.microphoneFailed(generation, .disconnected)
            }
            let input = engine.inputNode
            let source = input.outputFormat(forBus: 0)
            guard source.sampleRate > 0, source.channelCount > 0,
                  let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: source, to: target) else {
                throw URLError(.resourceUnavailable)
            }
            self.audio = engine
            input.installTap(onBus: 0, bufferSize: 2048, format: source) { [weak self] buffer, time in
                guard let self, time.isHostTimeValid, buffer.frameLength > 0 else { return }
                let start = AVAudioTime.seconds(forHostTime: time.hostTime)
                guard self.lock.withLock({ self.voiceSince == generation }), start >= generation,
                      AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid == route else { return }
                let sampleRate = source.sampleRate
                let position = time.sampleTime
                let sourceFrames = time.isSampleTimeValid ? position..<(position + Int64(buffer.frameLength)) : nil
                let count = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16000 / source.sampleRate))
                guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: count) else { return }
                var supplied = false
                var error: NSError?
                let result = converter.convert(to: out, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true
                    status.pointee = .haveData
                    return buffer
                }
                guard result != .error else { self.microphoneFailed(generation); return }
                guard let samples = out.int16ChannelData?[0], out.frameLength > 0 else { return }
                var rms: Float = 0
                if let floats = buffer.floatChannelData?[0] { vDSP_rmsqv(floats, 1, &rms, vDSP_Length(buffer.frameLength)) }
                let value = rms
                // Linearize admission and enqueue together. A subsequent close
                // queues behind accepted samples even if disk writes are slow.
                self.lock.withLock {
                    let frames = Self.admittedFrames(generation: generation, current: self.voiceSince,
                                                     count: Int(out.frameLength), start: start, through: Self.now)
                    guard frames > 0 else { return }
                    let bytes = Data(bytes: samples, count: frames * 2)
                    self.queue.async {
                        let frame = Int(max(0, start - self.origin) * 16000)
                        do {
                            try self.draft?.voice(bytes, atFrame: frame, generation: generation,
                                                  source: sourceFrames, sampleRate: sampleRate)
                        } catch { self.fail(error) }
                        Task { @MainActor [level = self.level] in level(value) }
                    }
                }
            }
            guard self.lock.withLock({ self.voiceSince == generation }) else { self.stopAudio(); return }
            try engine.start()
            Task { @MainActor [audible] in
                if self.lock.withLock({ self.voiceSince == generation }) { audible() }
            }
        } catch {
            self.stopAudio()
            try? session.setActive(false)
            let missing = self.preferredMic.map { uid in
                !(session.availableInputs?.contains(where: { $0.uid == uid }) ?? false)
            } ?? false
            self.microphoneFailed(generation, missing ? .missing : .unavailable)
        }
    }

    func cameras(front: Bool, split: Bool, muted: Bool) {
        let generation = self.lock.withLock {
            self.cameraGeneration &+= 1
            self.cameraSince.removeAll()
            return self.cameraGeneration
        }
        self.queue.async {
            guard self.lock.withLock({ self.open && self.cameraGeneration == generation }) else { return }
            if muted { self.stopVideo(); return }
            if self.video == nil || !(self.video is AVCaptureMultiCamSession) {
                self.configure(front: front)
            }
            let dual = self.video is AVCaptureMultiCamSession
            let useFront = dual ? (front || split) : self.front.connection != nil
            let useRear = dual ? (!front || split) : self.rear.connection != nil
            self.front.connection?.isEnabled = useFront
            self.rear.connection?.isEnabled = useRear
            for output in self.video?.outputs ?? [] {
                let lens = self.lenses[ObjectIdentifier(output)]
                output.connection(with: .video)?.isEnabled = lens == .front ? useFront : useRear
            }
            let back = self.rear.connection != nil && self.video?.isRunning == true
            let face = self.front.connection != nil && self.video?.isRunning == true
            let alternate = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil &&
                AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
            Task { @MainActor [available = self.available] in
                guard self.lock.withLock({ self.open && self.cameraGeneration == generation }) else { return }
                available(back, face, alternate)
                self.lock.withLock {
                    guard self.open && self.cameraGeneration == generation else { return }
                    self.cameraSince.removeAll()
                    if back && useRear { self.cameraSince[.rear] = Self.now }
                    if face && useFront { self.cameraSince[.front] = Self.now }
                }
            }
        }
    }

    private func stopVideo() {
        self.video?.stopRunning()
        self.video = nil
        self.rotations.removeAll()
        self.coordinators.removeAll()
        self.lenses.removeAll()
        self.rear.session = nil
        self.front.session = nil
    }

    private func configure(front: Bool) {
        self.stopVideo()
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified)
        let back = devices.devices.first { $0.position == .back }
        let selfie = devices.devices.first { $0.position == .front }
        if AVCaptureMultiCamSession.isMultiCamSupported, let back, let selfie,
           devices.supportedMultiCamDeviceSets.contains(where: { $0.contains(back) && $0.contains(selfie) }) {
            let duo = AVCaptureMultiCamSession()
            duo.automaticallyConfiguresApplicationAudioSession = false
            duo.beginConfiguration()
            let paired = self.attach(back, to: self.rear, in: duo, dual: true) &&
                self.attach(selfie, to: self.front, in: duo, dual: true)
            duo.commitConfiguration()
            if paired && duo.hardwareCost <= 1 {
                duo.startRunning()
                if duo.isRunning { self.video = duo; return }
            }
            self.stopVideo()
        }
        guard let selected = (front ? selfie : back) ?? selfie ?? back else { return }
        let session = AVCaptureSession()
        session.automaticallyConfiguresApplicationAudioSession = false
        session.beginConfiguration()
        if session.canSetSessionPreset(.medium) { session.sessionPreset = .medium }
        let attached = self.attach(selected, to: selected.position == .front ? self.front : self.rear, in: session, dual: false)
        session.commitConfiguration()
        if attached { session.startRunning(); self.video = session }
    }

    private func attach(_ device: AVCaptureDevice, to preview: AVCaptureVideoPreviewLayer,
                        in graph: AVCaptureSession, dual: Bool) -> Bool {
        if dual {
            let formats = device.formats.filter { $0.isMultiCamSupported && $0.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 } }
            guard let format = formats.min(by: {
                abs(Int($0.formatDescription.dimensions.width) - 640) < abs(Int($1.formatDescription.dimensions.width) - 640)
            }), (try? device.lockForConfiguration()) != nil else { return false }
            device.activeFormat = format
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            device.unlockForConfiguration()
        }
        guard let input = try? AVCaptureDeviceInput(device: device), graph.canAddInput(input) else { return false }
        if dual { input.videoMinFrameDurationOverride = CMTime(value: 1, timescale: 30) }
        graph.addInputWithNoConnections(input)
        guard let port = input.ports.first(where: { $0.mediaType == .video }) else { return false }
        preview.setSessionWithNoConnection(graph)
        let connection = AVCaptureConnection(inputPort: port, videoPreviewLayer: preview)
        guard graph.canAddConnection(connection) else { return false }
        graph.addConnection(connection)
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = device.position == .front
        }
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: self.queue)
        guard graph.canAddOutput(output) else { return false }
        graph.addOutputWithNoConnections(output)
        let frames = AVCaptureConnection(inputPorts: [port], output: output)
        guard graph.canAddConnection(frames) else { return false }
        graph.addConnection(frames)
        self.lenses[ObjectIdentifier(output)] = device.position == .front ? .front : .rear
        let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
        self.coordinators.append(rotation)
        self.rotations.append(rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new, .initial]) { _, change in
            if let angle = change.newValue, connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        })
        self.rotations.append(rotation.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new, .initial]) { _, change in
            if let angle = change.newValue, frames.isVideoRotationAngleSupported(angle) { frames.videoRotationAngle = angle }
        })
        return true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let time = sampleBuffer.presentationTimeStamp.seconds
        guard time.isFinite, let lens = self.lenses[ObjectIdentifier(output)],
              self.lock.withLock({ self.cameraSince[lens].map { time >= $0 } ?? false }) else { return }
        let ms = self.elapsed(time)
        guard self.bins[lens] != ms / 1000, let pixels = sampleBuffer.imageBuffer else { return }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let jpeg = self.context.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB(),
                                                          options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8]) else { return }
        do {
            try self.draft?.frame(jpeg, lens: lens, at: ms)
            self.bins[lens] = ms / 1000
        } catch { self.fail(error) }
    }
}
