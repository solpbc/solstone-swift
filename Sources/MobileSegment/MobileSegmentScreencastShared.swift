// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import os

nonisolated enum MobileSegmentScreencastPaths {
    static let mobileSegmentDirectoryName = "MobileSegment"
    static let screenFilename = "screen.mp4"
    static let screenPartFilename = "screen.mp4.part"
    static let screenAudioFilename = "screen-audio.m4a"
    static let screenAudioPartFilename = "screen-audio.m4a.part"
    static let screenLivenessFilename = "screen.live.json"
    static let screenWindowFilename = "screen.window.json"
    static let screenDiagnosticFilename = "screen.failed.json"

    static func activeSegmentRelativeDirectory(segmentID: UUID) -> String {
        "\(Self.mobileSegmentDirectoryName)/active/\(segmentID.uuidString)"
    }

    static func screenRelativePath(segmentID: UUID) -> String {
        "\(Self.activeSegmentRelativeDirectory(segmentID: segmentID))/\(Self.screenFilename)"
    }

    static func screenPartRelativePath(segmentID: UUID) -> String {
        "\(Self.activeSegmentRelativeDirectory(segmentID: segmentID))/\(Self.screenPartFilename)"
    }

    static func screenAudioRelativePath(segmentID: UUID) -> String {
        "\(Self.activeSegmentRelativeDirectory(segmentID: segmentID))/\(Self.screenAudioFilename)"
    }

    static func screenAudioPartRelativePath(segmentID: UUID) -> String {
        "\(Self.activeSegmentRelativeDirectory(segmentID: segmentID))/\(Self.screenAudioPartFilename)"
    }

    static func screenLivenessRelativePath(segmentID: UUID) -> String {
        "\(Self.activeSegmentRelativeDirectory(segmentID: segmentID))/\(Self.screenLivenessFilename)"
    }

    static func screenWindowRelativePath(segmentID: UUID) -> String {
        "\(Self.activeSegmentRelativeDirectory(segmentID: segmentID))/\(Self.screenWindowFilename)"
    }

    static func screenDiagnosticRelativePath(segmentID: UUID) -> String {
        "\(Self.activeSegmentRelativeDirectory(segmentID: segmentID))/\(Self.screenDiagnosticFilename)"
    }

    static func handoffRelativePath() -> String {
        "\(Self.mobileSegmentDirectoryName)/screencast/handoff/current.json"
    }

    static func runtimeRelativePath() -> String {
        "\(Self.mobileSegmentDirectoryName)/screencast/runtime/current.json"
    }

    static func heartbeatRelativePath() -> String {
        "\(Self.mobileSegmentDirectoryName)/screencast/runtime/heartbeat.json"
    }

    static func launchRelativePath() -> String {
        "\(Self.mobileSegmentDirectoryName)/screencast/runtime/launch.json"
    }

    static func runtimeDiagnosticRelativePath(sessionID: UUID) -> String {
        "\(Self.mobileSegmentDirectoryName)/screencast/runtime/diagnostics/\(sessionID.uuidString).failed.json"
    }

    static func url(root: URL, relativePath: String) -> URL {
        root.appendingPathComponent(relativePath, isDirectory: false)
    }

    static func screenURL(inSegmentDirectory directory: URL) -> URL {
        directory.appendingPathComponent(Self.screenFilename, isDirectory: false)
    }

    static func screenPartURL(inSegmentDirectory directory: URL) -> URL {
        directory.appendingPathComponent(Self.screenPartFilename, isDirectory: false)
    }

    static func screenAudioURL(inSegmentDirectory directory: URL) -> URL {
        directory.appendingPathComponent(Self.screenAudioFilename, isDirectory: false)
    }

    static func screenAudioPartURL(inSegmentDirectory directory: URL) -> URL {
        directory.appendingPathComponent(Self.screenAudioPartFilename, isDirectory: false)
    }

    static func screenLivenessURL(inSegmentDirectory directory: URL) -> URL {
        directory.appendingPathComponent(Self.screenLivenessFilename, isDirectory: false)
    }

    static func screenWindowURL(inSegmentDirectory directory: URL) -> URL {
        directory.appendingPathComponent(Self.screenWindowFilename, isDirectory: false)
    }

    static func screenDiagnosticURL(inSegmentDirectory directory: URL) -> URL {
        directory.appendingPathComponent(Self.screenDiagnosticFilename, isDirectory: false)
    }

    static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty else { throw MobileSegmentScreencastPathError.empty }
        guard !path.hasPrefix("/") else { throw MobileSegmentScreencastPathError.absolute(path) }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.contains(where: { $0.isEmpty }) else {
            throw MobileSegmentScreencastPathError.emptyComponent(path)
        }
        guard !components.contains("..") else { throw MobileSegmentScreencastPathError.parentTraversal(path) }
        guard components.first == Self.mobileSegmentDirectoryName else {
            throw MobileSegmentScreencastPathError.outsideMobileSegment(path)
        }
    }
}

nonisolated enum ScreencastDarwinEvent: String, CaseIterable, Sendable {
    case changed = "app.solstone.swift.screencast.changed"
    case handlerInitialized = "app.solstone.swift.screencast.handlerInitialized"

    func post() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(self.rawValue as CFString),
            nil, nil, true
        )
    }
}

nonisolated enum MobileSegmentScreencastPathError: Error, Equatable, Sendable {
    case empty
    case absolute(String)
    case emptyComponent(String)
    case parentTraversal(String)
    case outsideMobileSegment(String)
}

nonisolated enum MobileSegmentScreencastJSONStore {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func read<T: Decodable>(
        _ type: T.Type,
        from url: URL,
        decoder: JSONDecoder = Self.decoder()
    ) throws -> T {
        try decoder.decode(type, from: Data(contentsOf: url))
    }

    static func write<T: Encodable>(
        _ value: T,
        to url: URL,
        fileManager: FileManager = .default,
        encoder: JSONEncoder = Self.encoder()
    ) throws {
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tempURL = url
            .deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).tmp.\(UUID().uuidString)", isDirectory: false)
        do {
            try encoder.encode(value).write(to: tempURL)
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: url)
            }
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw error
        }
    }

    /// Moves the finished part to the final name. When an existing final cannot be recorded or measured,
    /// both files stay where the uploader finds them and a later pass classifies the part.
    @discardableResult
    static func finalizePart(
        partURL: URL,
        finalURL: URL,
        fileManager: FileManager = .default,
        replacement: JournalFinalReplacement? = nil
    ) throws -> JournalPartHandoff {
        try fileManager.createDirectory(
            at: finalURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if fileManager.fileExists(atPath: finalURL.path) {
            if let replacement {
                switch replacement.decision(partURL: partURL, finalURL: finalURL, fileManager: fileManager) {
                case .keepBoth:
                    replacement.recordKeepBoth()
                    return .keptBoth
                case .replace:
                    break
                }
            }
            _ = try fileManager.replaceItemAt(finalURL, withItemAt: partURL)
        } else {
            try fileManager.moveItem(at: partURL, to: finalURL)
        }
        return .moved
    }
}

nonisolated enum JournalPartHandoff: Equatable, Sendable {
    case moved
    /// The window's bytes stayed in the part beside an existing final. Capture goes on.
    case keptBoth
}

nonisolated enum MobileSegmentScreencastIdentity {
    static func segmentID(
        sessionID: UUID,
        scheduleAnchorMs: Int64,
        windowIndex: Int,
        schedulePeriodSeconds: Int = 300
    ) -> UUID {
        let name = "screencast-window:\(sessionID.uuidString.lowercased()):\(scheduleAnchorMs):\(windowIndex):\(schedulePeriodSeconds)"
        var bytes = Array(SHA256.hash(data: Data(name.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // RFC 4122 version 5
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5],
            bytes[6], bytes[7],
            bytes[8], bytes[9],
            bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    static func nowMs(from date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }

    static func windowIndex(
        nowMs: Int64,
        scheduleAnchorMs: Int64,
        schedulePeriodSeconds: Int = 300
    ) -> Int {
        max(0, Int((nowMs - scheduleAnchorMs) / Int64(schedulePeriodSeconds * 1000)))
    }

    static func windowStart(
        scheduleAnchorMs: Int64,
        windowIndex: Int,
        schedulePeriodSeconds: Int = 300
    ) -> Date {
        let ms = scheduleAnchorMs + Int64(windowIndex * schedulePeriodSeconds * 1000)
        return Date(timeIntervalSince1970: Double(ms) / 1000.0)
    }

    static func windowEnd(
        scheduleAnchorMs: Int64,
        windowIndex: Int,
        schedulePeriodSeconds: Int = 300
    ) -> Date {
        let ms = scheduleAnchorMs + Int64((windowIndex + 1) * schedulePeriodSeconds * 1000)
        return Date(timeIntervalSince1970: Double(ms) / 1000.0)
    }
}

nonisolated struct MobileSegmentScreencastHandoffRecord: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let revision: Int64
    let eventID: UUID
    let sessionID: UUID
    let segmentID: UUID
    let sourceSetVersion: Int
    let sourceSet: [MobileSegmentSource]
    let startedAt: Date
    let segmentDirectoryRelativePath: String
    let screenPartRelativePath: String
    let screenFinalRelativePath: String
    let desiredState: MobileSegmentScreencastDesiredState
    let scheduleAnchorMs: Int64
    let schedulePeriodSeconds: Int
    let lastHostUpdateAt: Date

    init(
        schemaVersion: Int = 1,
        revision: Int64,
        eventID: UUID,
        sessionID: UUID,
        segmentID: UUID,
        sourceSetVersion: Int,
        sourceSet: [MobileSegmentSource],
        startedAt: Date,
        segmentDirectoryRelativePath: String,
        screenPartRelativePath: String,
        screenFinalRelativePath: String,
        desiredState: MobileSegmentScreencastDesiredState = .writing,
        scheduleAnchorMs: Int64,
        schedulePeriodSeconds: Int = 300,
        lastHostUpdateAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.eventID = eventID
        self.sessionID = sessionID
        self.segmentID = segmentID
        self.sourceSetVersion = sourceSetVersion
        self.sourceSet = sourceSet
        self.startedAt = startedAt
        self.segmentDirectoryRelativePath = segmentDirectoryRelativePath
        self.screenPartRelativePath = screenPartRelativePath
        self.screenFinalRelativePath = screenFinalRelativePath
        self.desiredState = desiredState
        self.scheduleAnchorMs = scheduleAnchorMs
        self.schedulePeriodSeconds = schedulePeriodSeconds
        self.lastHostUpdateAt = lastHostUpdateAt
    }

    func derivedSegmentID(at now: Date) -> UUID {
        let nowMs = MobileSegmentScreencastIdentity.nowMs(from: now)
        let windowIndex = MobileSegmentScreencastIdentity.windowIndex(
            nowMs: nowMs,
            scheduleAnchorMs: self.scheduleAnchorMs,
            schedulePeriodSeconds: self.schedulePeriodSeconds
        )
        return MobileSegmentScreencastIdentity.segmentID(
            sessionID: self.sessionID,
            scheduleAnchorMs: self.scheduleAnchorMs,
            windowIndex: windowIndex,
            schedulePeriodSeconds: self.schedulePeriodSeconds
        )
    }
}

nonisolated enum MobileSegmentScreencastDesiredState: String, Codable, Sendable {
    case writing
    case stopping
    case closed
}

nonisolated struct MobileSegmentScreencastWindowSidecar: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sessionID: UUID
    let revision: Int64
    let windowIndex: Int
    let startedAt: Date
    var endedAt: Date?
    var acceptedFrameCount: Int
    var droppedFrameCount: Int

    init(
        schemaVersion: Int = 1,
        sessionID: UUID,
        revision: Int64,
        windowIndex: Int,
        startedAt: Date,
        endedAt: Date? = nil,
        acceptedFrameCount: Int = 0,
        droppedFrameCount: Int = 0
    ) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.revision = revision
        self.windowIndex = windowIndex
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.acceptedFrameCount = acceptedFrameCount
        self.droppedFrameCount = droppedFrameCount
    }
}

nonisolated struct MobileSegmentScreencastRuntimeRecord: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let revision: Int64
    let sessionID: UUID
    let state: MobileSegmentScreencastRuntimeState
    let startedAt: Date
    let lastSeenAt: Date
    let currentSegmentID: UUID?
    let currentHandoffRevision: Int64?
    // Dates in the shared store have second precision. Preserve the exact identity
    // of an autonomous window and evidence across empty subsequent windows.
    var scheduleAnchorMs: Int64?
    var launchedAt: Date?
    var sessionHasVideo: Bool?
    var firstVideoAt: Date?
    var hiddenFrameCount: Int?
    var lastHiddenReason: String?
    let acceptedFrameCount: Int
    let droppedFrameCount: Int

    init(
        schemaVersion: Int = 1,
        revision: Int64,
        sessionID: UUID,
        state: MobileSegmentScreencastRuntimeState,
        startedAt: Date,
        lastSeenAt: Date,
        currentSegmentID: UUID?,
        currentHandoffRevision: Int64?,
        acceptedFrameCount: Int,
        droppedFrameCount: Int
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.sessionID = sessionID
        self.state = state
        self.startedAt = startedAt
        self.lastSeenAt = lastSeenAt
        self.currentSegmentID = currentSegmentID
        self.currentHandoffRevision = currentHandoffRevision
        self.acceptedFrameCount = acceptedFrameCount
        self.droppedFrameCount = droppedFrameCount
    }
}

nonisolated enum MobileSegmentScreencastRuntimeState: String, Codable, Sendable {
    case broadcastStarted
    case writerOpen
    case finishing
    case finalized
    case failed
}

/// Written fail-soft when the broadcast upload handler initializes, so diagnostics
/// can distinguish an extension process that never instantiated from one that exited
/// before writing a runtime record.
nonisolated struct MobileSegmentScreencastLaunchRecord: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let initializedAt: Date
    let pid: Int32?
    let bundleVersion: String?

    init(
        schemaVersion: Int = 1,
        initializedAt: Date,
        pid: Int32? = nil,
        bundleVersion: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.initializedAt = initializedAt
        self.pid = pid
        self.bundleVersion = bundleVersion
    }
}

/// The extension's own pulse, one per broadcast session, written from launch on and kept beside
/// the runtime record so it outlives the windows the uploader moves or removes. iOS ends a
/// broadcast extension at its memory limit without a callback, and the red pill then names
/// "(null)": the last footprint and headroom here are how that death is told from another.
nonisolated struct MobileSegmentScreencastHeartbeat: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sessionID: UUID
    let launchedAt: Date
    let lastSeenAt: Date
    let footprintBytes: Int64?
    let availableBytes: Int64?

    init(
        schemaVersion: Int = 1,
        sessionID: UUID,
        launchedAt: Date,
        lastSeenAt: Date,
        footprintBytes: Int64?,
        availableBytes: Int64?
    ) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.launchedAt = launchedAt
        self.lastSeenAt = lastSeenAt
        self.footprintBytes = footprintBytes
        self.availableBytes = availableBytes
    }
}

nonisolated enum MobileSegmentScreencastProcessMemory {
    /// This process's physical footprint, the figure iOS holds an extension's memory limit to.
    static func footprintBytes() -> Int64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int64(info.phys_footprint)
    }

    /// How much more this process may take before the system ends it.
    static func availableBytes() -> Int64? {
        let available = os_proc_available_memory()
        return available > 0 ? Int64(available) : nil
    }
}

nonisolated struct MobileSegmentScreencastSegmentLiveness: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sessionID: UUID
    let segmentID: UUID
    let handoffRevision: Int64
    let lastSeenAt: Date
    let acceptedFrameCount: Int
    let droppedFrameCount: Int

    init(
        schemaVersion: Int = 1,
        sessionID: UUID,
        segmentID: UUID,
        handoffRevision: Int64,
        lastSeenAt: Date,
        acceptedFrameCount: Int,
        droppedFrameCount: Int
    ) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.segmentID = segmentID
        self.handoffRevision = handoffRevision
        self.lastSeenAt = lastSeenAt
        self.acceptedFrameCount = acceptedFrameCount
        self.droppedFrameCount = droppedFrameCount
    }
}

nonisolated struct MobileSegmentScreencastDiagnostic: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sessionID: UUID
    let segmentID: UUID?
    let handoffRevision: Int64?
    let reason: MobileSegmentScreencastDiagnosticReason
    let message: String
    let startedAt: Date?
    let endedAt: Date
    let acceptedFrameCount: Int
    let droppedFrameCount: Int
    let createdAt: Date

    init(
        schemaVersion: Int = 1,
        sessionID: UUID,
        segmentID: UUID?,
        handoffRevision: Int64?,
        reason: MobileSegmentScreencastDiagnosticReason,
        message: String,
        startedAt: Date?,
        endedAt: Date,
        acceptedFrameCount: Int,
        droppedFrameCount: Int,
        createdAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.segmentID = segmentID
        self.handoffRevision = handoffRevision
        self.reason = reason
        self.message = message
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.acceptedFrameCount = acceptedFrameCount
        self.droppedFrameCount = droppedFrameCount
        self.createdAt = createdAt
    }
}

nonisolated enum MobileSegmentScreencastDiagnosticReason: String, Codable, Sendable, CaseIterable {
    case noVideo = "no_video"
    case finalizeTimeout = "finalize_timeout"
    case writerFailure = "writer_failure"
    case filesystemHandoffFailure = "filesystem_handoff_failure"
    case appGroupUnavailable = "app_group_unavailable"
    case storageLow = "storage_low"

    var ownerSentence: String {
        MobileSegmentScreencastStopPolicy.ownerSentence(for: self)
    }
}

nonisolated enum ScreencastBroadcastWriterOutcome: Equatable, Sendable {
    case completed
    case noVideo
    case finalizeTimeout
    case writerFailure(String)
    case filesystemHandoffFailure(String)
    /// The window could not be written or moved because this device ran out of space.
    case storageFull(String)
    case keptBoth

    var diagnosticReason: MobileSegmentScreencastDiagnosticReason? {
        switch self {
        case .completed, .keptBoth:
            nil
        case .noVideo:
            .noVideo
        case .finalizeTimeout:
            .finalizeTimeout
        case .writerFailure:
            .writerFailure
        case .filesystemHandoffFailure:
            .filesystemHandoffFailure
        case .storageFull:
            .storageLow
        }
    }

    /// A writer that stopped for lack of space says so; any other stop is a writer failure.
    /// The message is the writer's state, then the system's error code when there is one.
    static func writerStopped(_ state: String, error: (any Error)?) -> ScreencastBroadcastWriterOutcome {
        let message = error.map { "\(state) \(DiagnosticErrorCode.describe($0))" } ?? state
        return MobileSegmentScreencastStoragePolicy.isOutOfSpace(error) ? .storageFull(message) : .writerFailure(message)
    }

    /// Moving the finished window into place failed: for lack of space, or otherwise.
    static func handoffFailed(_ error: any Error) -> ScreencastBroadcastWriterOutcome {
        let code = DiagnosticErrorCode.describe(error)
        return MobileSegmentScreencastStoragePolicy.isOutOfSpace(error) ? .storageFull(code) : .filesystemHandoffFailure(code)
    }

    /// Completed only when the window's bytes are at the final file and the part is gone.
    static func handoff(partRemains: Bool, finalExists: Bool) -> ScreencastBroadcastWriterOutcome {
        if partRemains || !finalExists {
            return .filesystemHandoffFailure("bytes_not_at_final")
        }
        return .completed
    }
}

nonisolated enum MobileSegmentScreencastStopPolicy {
    static let errorDomain = "app.solstone.swift.screencast"

    static func shouldErrorExit(for reason: MobileSegmentScreencastDiagnosticReason) -> Bool {
        switch reason {
        case .storageLow, .appGroupUnavailable, .finalizeTimeout, .writerFailure, .filesystemHandoffFailure:
            true
        case .noVideo:
            false
        }
    }

    static func stopError(for reason: MobileSegmentScreencastDiagnosticReason) -> NSError {
        NSError(
            domain: self.errorDomain,
            code: 100,
            userInfo: [
                NSLocalizedDescriptionKey: self.ownerSentence(for: reason),
                NSLocalizedFailureReasonErrorKey: self.ownerSentence(for: reason),
            ]
        )
    }

    static func ownerSentence(for reason: MobileSegmentScreencastDiagnosticReason) -> String {
        switch reason {
        case .storageLow:
            AppStrings.ios_transfer_screencaststoragelowtext()
        case .appGroupUnavailable:
            AppStrings.ios_transfer_screencastunavailabletext()
        case .noVideo:
            AppStrings.ios_transfer_screencastnovideotext()
        case .finalizeTimeout:
            AppStrings.ios_transfer_screencastfinalizetimeouttext()
        case .writerFailure:
            AppStrings.ios_transfer_screencastfinalizefailedtext()
        case .filesystemHandoffFailure:
            AppStrings.ios_transfer_screencastfilesystemfailedtext()
        }
    }
}

nonisolated enum MobileSegmentScreencastStoragePolicy {
    /// `AVError.diskFull`, spelled out so this file stays free of AVFoundation.
    static let avFoundationErrorDomain = "AVFoundationErrorDomain"
    static let avErrorDiskFull = -11807

    /// A failed write's reason: storage when the device is out of space, else the caller's own.
    static func reason(
        for error: any Error,
        otherwise reason: MobileSegmentScreencastDiagnosticReason
    ) -> MobileSegmentScreencastDiagnosticReason {
        self.isOutOfSpace(error) ? .storageLow : reason
    }

    /// Whether a write failed because the device is out of space. The broadcast extension's
    /// sandbox denies reading free space, so screen learns of a full disk only from the failure.
    static func isOutOfSpace(_ error: (any Error)?) -> Bool {
        var current = error.map { $0 as NSError }
        var depth = 0
        while let error = current, depth < DiagnosticErrorCode.maxDepth {
            switch (error.domain, error.code) {
            case (Self.avFoundationErrorDomain, Self.avErrorDiskFull),
                 (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError),
                 (NSPOSIXErrorDomain, Int(ENOSPC)):
                return true
            default:
                current = error.userInfo[NSUnderlyingErrorKey] as? NSError
                depth += 1
            }
        }
        return false
    }
}

nonisolated enum MobileSegmentScreencastFramePolicy {
    static let minFrameIntervalSeconds: Double = 1.0

    static func acceptsVideoFrame(
        ptsSeconds: Double,
        lastAcceptedPTSSeconds: Double?
    ) -> Bool {
        guard ptsSeconds.isFinite else { return false }
        guard let lastAcceptedPTSSeconds else { return true }
        return ptsSeconds - lastAcceptedPTSSeconds >= Self.minFrameIntervalSeconds
    }
}

nonisolated enum MobileSegmentScreencastSampleKind: Sendable, Equatable {
    case video
    case audioApp
    case audioMic
    case unknown
}

nonisolated enum MobileSegmentScreencastSamplePolicy {
    static func accepts(_ kind: MobileSegmentScreencastSampleKind) -> Bool {
        kind == .video || kind == .audioMic
    }
}

nonisolated enum MobileSegmentScreencastWriterConfiguration {
    static let writesAudioTrack = false
    static let movieFragmentIntervalSeconds: TimeInterval = 1
}

nonisolated enum MobileSegmentScreencastLivenessPolicy {
    static let livenessRefreshIntervalSeconds: TimeInterval = 2
    static let livenessStaleWindowSeconds: TimeInterval = 10

    static func isFresh(lastSeenAt: Date, now: Date, staleWindow: TimeInterval = Self.livenessStaleWindowSeconds) -> Bool {
        now.timeIntervalSince(lastSeenAt) <= staleWindow
    }
}

nonisolated enum MobileSegmentScreencastSampleOrientation: UInt32, Codable, Sendable {
    case up = 1
    case upMirrored = 2
    case down = 3
    case downMirrored = 4
    case leftMirrored = 5
    case right = 6
    case rightMirrored = 7
    case left = 8

    var swapsAxes: Bool {
        switch self {
        case .left, .leftMirrored, .right, .rightMirrored:
            true
        case .up, .upMirrored, .down, .downMirrored:
            false
        }
    }
}

nonisolated struct MobileSegmentScreencastCanvasDimensions: Equatable, Sendable {
    let width: Int
    let height: Int
}

nonisolated struct MobileSegmentScreencastAspectFit: Equatable, Sendable {
    let scale: CGFloat
    let offsetX: CGFloat
    let offsetY: CGFloat

    var transform: CGAffineTransform {
        CGAffineTransform(translationX: self.offsetX, y: self.offsetY)
            .scaledBy(x: self.scale, y: self.scale)
    }
}

nonisolated enum MobileSegmentScreencastGeometry {
    static func outputDimensions(
        sourceWidth: Int,
        sourceHeight: Int,
        orientation: MobileSegmentScreencastSampleOrientation
    ) -> MobileSegmentScreencastCanvasDimensions {
        let displayedWidth = orientation.swapsAxes ? sourceHeight : sourceWidth
        let displayedHeight = orientation.swapsAxes ? sourceWidth : sourceHeight
        if displayedHeight > displayedWidth {
            return MobileSegmentScreencastCanvasDimensions(width: 720, height: 1280)
        }
        return MobileSegmentScreencastCanvasDimensions(width: 1280, height: 720)
    }

    static func aspectFit(
        sourceWidth: CGFloat,
        sourceHeight: CGFloat,
        canvasWidth: CGFloat,
        canvasHeight: CGFloat
    ) -> MobileSegmentScreencastAspectFit {
        let scale = min(canvasWidth / sourceWidth, canvasHeight / sourceHeight)
        let offsetX = (canvasWidth - sourceWidth * scale) / 2
        let offsetY = (canvasHeight - sourceHeight * scale) / 2
        return MobileSegmentScreencastAspectFit(scale: scale, offsetX: offsetX, offsetY: offsetY)
    }
}
