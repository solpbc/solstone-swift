// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AVFoundation
import Foundation

@MainActor
final class MockObserverRecorder: ObserverRecording {
    var onMeter: (@Sendable (Float, TimeInterval) -> Void)?
    var onInterruption: (@Sendable (ObserverInterruptionEvent) -> Void)?
    var onEngineFault: (@Sendable (ObserverEngineFault) -> Void)?
    var onPhoneAudioFault: (@Sendable (PhoneAudioWriterFault) -> Void)?
    var permissionGranted = true
    var permissionDelay: Duration?
    var startCallCount = 0
    var rotateCallCount = 0
    var stopCallCount = 0
    var pauseCallCount = 0
    var resumeCallCount = 0
    var restartCallCount = 0
    var didActivateSession = true
    var startError: (any Error)?
    var rotateError: (any Error)?
    var stopError: (any Error)?
    var resumeError: (any Error)?
    var restartError: (any Error)?
    var lastStartURL: URL?
    var lastStartSegmentID: UUID?
    var lastStartSessionID: UUID?
    var lastRotateURL: URL?
    var lastRotateSegmentID: UUID?
    var lastRotateSessionID: UUID?
    var currentURL: URL?
    var nextChunkDuration: TimeInterval = 5
    var onStartCall: ((UUID, UUID) async -> Void)?
    var onStopCall: (() async -> Void)?
    var onResumeCall: (() async -> Void)?
    var onRestartCall: (() async -> Void)?

    func requestPermission() async -> Bool {
        if let permissionDelay {
            try? await Task.sleep(for: permissionDelay)
        }
        return self.permissionGranted
    }

    func start(url: URL, segmentID: UUID, sessionID: UUID, mode: ObserverMode) async throws -> ObserverRecordingStartResult {
        self.startCallCount += 1
        self.lastStartURL = url
        self.lastStartSegmentID = segmentID
        self.lastStartSessionID = sessionID
        self.currentURL = url
        await self.onStartCall?(segmentID, sessionID)
        if let startError { throw startError }
        try Data("audio".utf8).write(to: url)
        return ObserverRecordingStartResult(didActivateSession: self.didActivateSession)
    }

    func rotate(to url: URL, segmentID: UUID, sessionID: UUID) async throws -> ObserverRecordedChunk? {
        self.rotateCallCount += 1
        self.lastRotateURL = url
        self.lastRotateSegmentID = segmentID
        self.lastRotateSessionID = sessionID
        if let rotateError { throw rotateError }
        let finalized = self.currentURL.map { ObserverRecordedChunk(url: $0, duration: self.nextChunkDuration) }
        self.currentURL = url
        try Data("audio".utf8).write(to: url)
        return finalized
    }

    func stop() async throws -> ObserverRecordedChunk? {
        self.stopCallCount += 1
        await self.onStopCall?()
        if let stopError { throw stopError }
        defer { self.currentURL = nil }
        return self.currentURL.map { ObserverRecordedChunk(url: $0, duration: self.nextChunkDuration) }
    }

    func pause() async {
        self.pauseCallCount += 1
    }

    func resume() async throws {
        self.resumeCallCount += 1
        await self.onResumeCall?()
        if let resumeError { throw resumeError }
    }

    func restart() async throws {
        self.restartCallCount += 1
        await self.onRestartCall?()
        if let restartError { throw restartError }
    }

    func emitMeter(level: Float, duration: TimeInterval) {
        self.onMeter?(level, duration)
    }

    func emitInterruption(_ event: ObserverInterruptionEvent) {
        self.onInterruption?(event)
    }

    func emitEngineFault(_ fault: ObserverEngineFault) {
        self.onEngineFault?(fault)
    }

    func emitPhoneAudioFault(_ fault: PhoneAudioWriterFault) {
        self.onPhoneAudioFault?(fault)
    }
}
