// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreMedia
import Darwin
import Foundation
import os

nonisolated enum GlowFeature {
    static let enabled = true
}

/// The app holds the lease until its last visible frame has been covered. A separate
/// transaction lock lets the extension distinguish a stalled UI from process death.
nonisolated final class GlowIsolation: Sendable {
    nonisolated struct Window: Codable, Sendable {
        let start: Date
        var end: Date?

        let hostStart: Double
        var hostEnd: Double?

        mutating func finish(now: Date, host: Double) {
            self.end = now
            self.hostEnd = host
        }

        func overlaps(_ date: Date, until: Date?, sample: ClosedRange<Double>?) -> Bool {
            // ReplayKit can deliver a pre-close sample after the wall clock changed.
            if let sample, let hostEnd, hostEnd >= self.hostStart,
               sample.overlaps(self.hostStart ... hostEnd) { return true }
            let elapsed = max(0, (self.hostEnd ?? self.hostStart) - self.hostStart)
            let first = min(self.start, self.end?.addingTimeInterval(-elapsed) ?? self.start)
            let last = max(self.start.addingTimeInterval(elapsed), self.end ?? .distantFuture)
            return floor((until ?? date).timeIntervalSince1970) >= floor(first.timeIntervalSince1970)
                && floor(date.timeIntervalSince1970) <= floor(last.timeIntervalSince1970)
        }
    }

    nonisolated struct Broadcast: Sendable {
        let firstWindow: Int
        let started: Double
    }
    private static let broadcast = OSAllocatedUnfairLock<Broadcast?>(initialState: nil)

    // A ReplayKit stream cannot survive a reboot. Mark the ledger position
    // before its first admitted sample, retaining an already-open interval.
    // Later wall clock changes cannot invalidate an overlapping host PTS.
    func baseline() throws -> Broadcast {
        var info = stat()
        if lstat(self.directory.path, &info) != 0 {
            guard errno == ENOENT else { throw CocoaError(.fileReadNoPermission) }
            return Broadcast(firstWindow: 0, started: Self.hostTime)
        }
        return try self.transaction { windows in
            let past = windows.last?.end == nil ? max(0, windows.count - 1) : windows.count
            return Broadcast(firstWindow: past, started: Self.hostTime)
        }
    }

    static func beginBroadcast() throws {
        guard GlowFeature.enabled else { return }
        self.broadcast.withLock { $0 = nil }
        let baseline = try GlowIsolation(root: AppGroupContainer.rootURL()).baseline()
        self.broadcast.withLock { $0 = baseline }
    }

    static var hostTime: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    private let directory: URL
    private var ledger: URL { self.directory.appendingPathComponent("windows") }
    private var lease: URL { self.directory.appendingPathComponent("lease") }

    init(root: URL) {
        self.directory = root.appendingPathComponent("GlowIsolation", isDirectory: true)
    }

    private func openLock(_ url: URL, blocking: Bool) throws -> Int32 {
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        if flock(fd, blocking ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    private func transaction<T>(_ work: (inout [Window]) throws -> T) throws -> T {
        let fd = try self.openLock(self.directory.appendingPathComponent("transaction"), blocking: true)
        defer { close(fd) }
        var windows: [Window]
        do {
            windows = try PropertyListDecoder().decode([Window].self, from: Data(contentsOf: self.ledger))
        } catch CocoaError.fileReadNoSuchFile {
            windows = []
        }
        let before = windows.last?.end
        let count = windows.count
        let value = try work(&windows)
        if before != windows.last?.end || windows.count != count {
            try PropertyListEncoder().encode(windows).write(to: self.ledger, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return value
    }

    func begin(now: Date = Date(), host: Double = GlowIsolation.hostTime) throws -> Int32 {
        var directory = self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)
        let fd = try self.openLock(self.lease, blocking: false)
        do {
            try self.transaction { windows in
                if let last = windows.last, last.end == nil { windows[windows.count - 1].finish(now: now, host: host) }
                windows.append(Window(start: now, hostStart: host))
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    func clockChanged(now: Date = Date(), host: Double = GlowIsolation.hostTime) throws {
        try self.transaction { windows in
            guard windows.last?.end == nil, !windows.isEmpty else { return }
            windows[windows.count - 1].finish(now: now, host: host)
            windows.append(Window(start: now, hostStart: host))
        }
    }

    func end(_ fd: Int32, now: Date = Date(), host: Double = GlowIsolation.hostTime) throws {
        defer { close(fd) }
        try self.transaction { windows in
            guard let last = windows.last, last.end == nil else { return }
            windows[windows.count - 1].finish(now: now, host: host)
        }
    }

    func excludes(_ date: Date, until: Date? = nil, now: Date = Date(), sample: ClosedRange<Double>? = nil, firstWindow: Int = 0) throws -> Bool {
        var info = stat()
        if lstat(self.directory.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw CocoaError(.fileReadNoPermission)
        }
        return try self.transaction { windows in
            if let last = windows.last, last.end == nil {
                do {
                    let abandoned = try self.openLock(self.lease, blocking: false)
                    defer { close(abandoned) }
                    windows[windows.count - 1].finish(now: now, host: Self.hostTime)
                } catch POSIXError.EAGAIN {
                    if until != nil { return true }
                    // Account for a backwards jump even before the owning app
                    // receives significantTimeChangeNotification.
                    if now < last.start && date >= now.addingTimeInterval(-max(0, Self.hostTime - last.hostStart) - 1) {
                        return true
                    }
                }
            }
            guard firstWindow <= windows.count else { return true }
            return windows.dropFirst(firstWindow).contains { $0.overlaps(date, until: until, sample: sample) }
        }
    }

    static func hidesScreenshot(_ date: Date) -> Bool {
        guard GlowFeature.enabled else { return false }
        do { return try GlowIsolation(root: AppGroupContainer.rootURL()).excludes(date) }
        catch { return true }
    }

    nonisolated enum SampleExclusionReason: String, Equatable, Sendable {
        case noBaseline
        case invalidPTS
        case preStart
        case futurePTS
        case invalidSpan
        case activeOrPastGlow
        case error
    }

    static let futurePTSToleranceSeconds: Double = 0.25

    static func hidesSample(_ sample: CMSampleBuffer) -> Bool {
        self.sampleExclusion(sample) != nil
    }

    static func sampleExclusion(_ sample: CMSampleBuffer) -> SampleExclusionReason? {
        self.sampleExclusion(
            sample,
            baseline: self.broadcast.withLock { $0 },
            hostTime: Self.hostTime,
            now: Date(),
            rootURL: { try AppGroupContainer.rootURL() }
        )
    }

    static func sampleExclusion(
        _ sample: CMSampleBuffer,
        baseline: Broadcast?,
        hostTime: Double,
        now: Date,
        rootURL: () throws -> URL
    ) -> SampleExclusionReason? {
        guard GlowFeature.enabled else { return nil }
        guard let baseline else { return .noBaseline }
        let pts = sample.presentationTimeStamp.seconds
        let duration = sample.duration.seconds
        guard pts.isFinite else { return .invalidPTS }
        guard pts >= baseline.started else { return .preStart }
        let rawAge = hostTime - pts
        guard rawAge.isFinite else { return .invalidPTS }
        guard rawAge >= -Self.futurePTSToleranceSeconds else { return .futurePTS }
        let age = max(0, rawAge)
        let span = sample.imageBuffer == nil ? duration : 0
        guard span.isFinite, span >= 0, span > 0 || sample.imageBuffer != nil else { return .invalidSpan }
        let start = now.addingTimeInterval(-age)
        do {
            let excluded = try GlowIsolation(root: rootURL()).excludes(
                start, until: start.addingTimeInterval(span), now: now, sample: pts ... (pts + span), firstWindow: baseline.firstWindow
            )
            return excluded ? .activeOrPastGlow : nil
        } catch { return .error }
    }
}
