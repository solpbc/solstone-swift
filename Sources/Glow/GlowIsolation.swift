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

    private nonisolated struct FileIdentity: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        let mode: mode_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        init?(regularStat info: stat) {
            guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            self.dev = info.st_dev
            self.ino = info.st_ino
            self.mode = info.st_mode
            self.size = info.st_size
            self.mtimeSec = Int(info.st_mtimespec.tv_sec)
            self.mtimeNsec = Int(info.st_mtimespec.tv_nsec)
            self.ctimeSec = Int(info.st_ctimespec.tv_sec)
            self.ctimeNsec = Int(info.st_ctimespec.tv_nsec)
        }
    }

    private nonisolated struct CachedLedger: Sendable {
        let identity: FileIdentity
        let windows: [Window]
    }

    private nonisolated struct LedgerCacheState: Sendable {
        static let maxEntries = 16
        var entries: [String: CachedLedger] = [:]
        var order: [String] = []

        mutating func remove(_ key: String) {
            guard self.entries.removeValue(forKey: key) != nil else { return }
            self.order.removeAll { $0 == key }
        }

        mutating func store(_ entry: CachedLedger, for key: String) {
            if self.entries[key] != nil {
                self.entries[key] = entry
                return
            }
            while self.order.count >= Self.maxEntries {
                let evicted = self.order.removeFirst()
                self.entries.removeValue(forKey: evicted)
            }
            self.entries[key] = entry
            self.order.append(key)
        }
    }

    private static let broadcast = OSAllocatedUnfairLock<Broadcast?>(initialState: nil)
    private static let ledgerCache = OSAllocatedUnfairLock(initialState: LedgerCacheState())
    private static let decodeCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

    static var ledgerDecodeCount: Int {
        Self.decodeCounter.withLock { $0 }
    }

    // A ReplayKit stream cannot survive a reboot. Mark the ledger position
    // before its first admitted sample, retaining an already-open interval.
    // Later wall clock changes cannot invalidate an overlapping host PTS.
    func baseline() throws -> Broadcast {
        var info = stat()
        if lstat(self.directoryPath, &info) != 0 {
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
    private let ledger: URL
    private let directoryPath: String
    private let ledgerPath: String
    private let leasePath: String
    private let transactionPath: String

    init(root: URL) {
        let directory = root.appendingPathComponent("GlowIsolation", isDirectory: true)
        let ledger = directory.appendingPathComponent("windows")
        let directoryPath = directory.path
        let base = directoryPath.hasSuffix("/") ? directoryPath : directoryPath + "/"
        self.directory = directory
        self.ledger = ledger
        self.directoryPath = directoryPath
        self.ledgerPath = ledger.path
        self.leasePath = base + "lease"
        self.transactionPath = base + "transaction"
    }

    private func invalidateCache() {
        Self.ledgerCache.withLock { $0.remove(self.directoryPath) }
    }

    private func updateCache(identity: FileIdentity, windows: [Window]) {
        // Never cache open-window ledgers so lease liveness is always checked under flock.
        guard windows.last == nil || windows.last?.end != nil else {
            self.invalidateCache()
            return
        }
        let entry = CachedLedger(identity: identity, windows: windows)
        Self.ledgerCache.withLock { $0.store(entry, for: self.directoryPath) }
    }

    private func openLock(_ path: String, blocking: Bool) throws -> Int32 {
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        if flock(fd, blocking ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    private func readLedgerFromDisk() throws -> (windows: [Window], identity: FileIdentity?) {
        var ledgerFD: Int32 = -1
        while true {
            ledgerFD = open(self.ledgerPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if ledgerFD >= 0 { break }
            let code = errno
            if code == EINTR { continue }
            self.invalidateCache()
            if code == ENOENT { return ([], nil) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { close(ledgerFD) }

        var info = stat()
        guard fstat(ledgerFD, &info) == 0 else {
            let code = errno
            self.invalidateCache()
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard let identity = FileIdentity(regularStat: info),
              info.st_size >= 0,
              let expectedSize = Int(exactly: info.st_size) else {
            self.invalidateCache()
            throw CocoaError(.fileReadNoPermission)
        }

        var data = Data()
        data.reserveCapacity(min(expectedSize, 1_048_576))
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(ledgerFD, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else if count == 0 {
                break
            } else {
                let code = errno
                if code == EINTR { continue }
                self.invalidateCache()
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }

        var finalInfo = stat()
        guard data.count == expectedSize,
              fstat(ledgerFD, &finalInfo) == 0,
              FileIdentity(regularStat: finalInfo) == identity else {
            self.invalidateCache()
            throw CocoaError(.fileReadUnknown)
        }

        Self.decodeCounter.withLock { $0 += 1 }
        do {
            let windows = try PropertyListDecoder().decode([Window].self, from: data)
            return (windows, identity)
        } catch {
            self.invalidateCache()
            throw error
        }
    }

    private func transaction<T>(_ work: (inout [Window]) throws -> T) throws -> T {
        let fd: Int32
        do {
            fd = try self.openLock(self.transactionPath, blocking: true)
        } catch {
            self.invalidateCache()
            throw error
        }
        defer { close(fd) }

        let loaded = try self.readLedgerFromDisk()
        var windows = loaded.windows
        let readIdentity = loaded.identity
        let before = windows.last?.end
        let count = windows.count
        let value: T
        do {
            value = try work(&windows)
        } catch {
            self.invalidateCache()
            throw error
        }

        if before != windows.last?.end || windows.count != count {
            do {
                try PropertyListEncoder().encode(windows).write(
                    to: self.ledger,
                    options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                )
            } catch {
                self.invalidateCache()
                throw error
            }
            var writtenInfo = stat()
            if lstat(self.ledgerPath, &writtenInfo) == 0,
               let writtenIdentity = FileIdentity(regularStat: writtenInfo) {
                self.updateCache(identity: writtenIdentity, windows: windows)
            } else {
                self.invalidateCache()
            }
        } else if let readIdentity {
            self.updateCache(identity: readIdentity, windows: windows)
        } else {
            self.invalidateCache()
        }
        return value
    }

    func begin(now: Date = Date(), host: Double = GlowIsolation.hostTime) throws -> Int32 {
        var directory = self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)
        let fd = try self.openLock(self.leasePath, blocking: false)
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
        var ledgerInfo = stat()
        if lstat(self.ledgerPath, &ledgerInfo) == 0 {
            guard let identity = FileIdentity(regularStat: ledgerInfo) else {
                self.invalidateCache()
                throw CocoaError(.fileReadNoPermission)
            }
            let cachedWindows: [Window]? = Self.ledgerCache.withLock { state in
                guard let entry = state.entries[self.directoryPath], entry.identity == identity else {
                    return nil
                }
                return entry.windows
            }
            if let windows = cachedWindows {
                guard firstWindow <= windows.count else { return true }
                return windows.dropFirst(firstWindow).contains { $0.overlaps(date, until: until, sample: sample) }
            }
        } else {
            let code = errno
            self.invalidateCache()
            guard code == ENOENT else {
                throw CocoaError(.fileReadNoPermission)
            }
            var directoryInfo = stat()
            if lstat(self.directoryPath, &directoryInfo) != 0 {
                if errno == ENOENT { return false }
                throw CocoaError(.fileReadNoPermission)
            }
        }
        return try self.transaction { windows in
            if let last = windows.last, last.end == nil {
                do {
                    let abandoned = try self.openLock(self.leasePath, blocking: false)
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
