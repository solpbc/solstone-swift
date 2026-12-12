// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreMedia
import Darwin
import Foundation

nonisolated enum GlowFeature {
    static let enabled = false
}

/// The app holds the lease until its last visible frame has been covered. A separate
/// transaction lock lets the extension distinguish a stalled UI from process death.
nonisolated final class GlowIsolation: Sendable {
    nonisolated struct Window: Codable, Sendable {
        let start: Date
        var end: Date?

        func includes(_ date: Date) -> Bool {
            let second = floor(date.timeIntervalSince1970)
            return second >= floor(self.start.timeIntervalSince1970)
                && second <= floor(self.end?.timeIntervalSince1970 ?? .infinity)
        }
    }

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

    func begin(now: Date = Date()) throws -> Int32 {
        var directory = self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)
        let fd = try self.openLock(self.lease, blocking: false)
        do {
            try self.transaction { windows in
                if let last = windows.last, last.end == nil { windows[windows.count - 1].end = now }
                windows.append(Window(start: now))
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    func end(_ fd: Int32, now: Date = Date()) throws {
        defer { close(fd) }
        try self.transaction { windows in
            guard let last = windows.last, last.end == nil else { return }
            windows[windows.count - 1].end = max(last.start, now)
        }
    }

    func excludes(_ date: Date, until: Date? = nil, now: Date = Date()) throws -> Bool {
        guard FileManager.default.fileExists(atPath: self.directory.path) else { return false }
        return try self.transaction { windows in
            if let last = windows.last, last.end == nil {
                do {
                    let abandoned = try self.openLock(self.lease, blocking: false)
                    defer { close(abandoned) }
                    windows[windows.count - 1].end = max(last.start, now)
                } catch POSIXError.EAGAIN {
                    if until != nil { return true }
                }
            }
            return windows.contains { $0.includes(date) || (until.map($0.includes) ?? false) }
        }
    }

    static func hidesScreenshot(_ date: Date) -> Bool {
        guard GlowFeature.enabled else { return false }
        do { return try GlowIsolation(root: AppGroupContainer.rootURL()).excludes(date) }
        catch { return true }
    }

    static func hidesSample(_ sample: CMSampleBuffer) -> Bool {
        guard GlowFeature.enabled else { return false }
        let age = CMClockGetTime(CMClockGetHostTimeClock()).seconds - sample.presentationTimeStamp.seconds
        let duration = sample.duration.seconds
        let now = Date()
        let start = now.addingTimeInterval(age.isFinite && age >= 0 ? -age : 0)
        do {
            return try GlowIsolation(root: AppGroupContainer.rootURL()).excludes(
                start, until: start.addingTimeInterval(duration.isFinite ? max(0, duration) : 0), now: now
            )
        } catch { return true }
    }
}
