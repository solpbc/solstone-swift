// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import os

private nonisolated let sourceIntakeLog = Logger(subsystem: "app.solstone.swift", category: "source-intake")

// `flock` is both a function and a struct, so a Swift import of the name is ambiguous.
@_silgen_name("flock")
private nonisolated func sourceIntakeFlock(_ fd: Int32, _ operation: Int32) -> Int32

nonisolated enum SourceIntakeError: Error, Equatable {
    case lockTimeout
    case seenLogUnreadable
}

/// A lane whose counted keys are only ever added. Older keys live in the lane's own file, one per
/// line, which is only appended to; `intake.json` keeps the newest few beside the totals.
nonisolated enum SourceIntakeSeenLog: String, CaseIterable, Sendable {
    case audio
    case screen
    case location
    case watch
    case imports = "import"
    case screenshots
    case photos
    case folders
    case calendar

    var fileName: String { "seen-\(self.rawValue).log" }
}

nonisolated enum SourceIntakeResult: Equatable, Sendable {
    case recorded
    case unchanged
    /// The file is unreadable, or this caller does not fail the keep.
    case skipped
    case lockTimeout
    /// Calendar has not seeded yet. The caller flags the identity and does not create the file.
    case flagOnly
    /// The replace did not land. The caller leaves its own retry mark.
    case failed
}

nonisolated struct ObsidianUnappliedIntakeOp: Codable, Equatable, Sendable {
    var hash: String
    var intakeTime: Date
    var sequence: UInt64 = 0
    var kind: Kind = .keep
    var previousHash: String? = nil
    var baselineHashes: [String] = []

    enum Kind: String, Codable, Sendable { case seed, keep, move, remove }
}

nonisolated struct SourceIntakeLane: Equatable, Sendable {
    var total: Int
    var last: Date?
}

nonisolated struct SourceIntakeSnapshot: Equatable, Sendable {
    var started: String
    var audio: SourceIntakeLane
    var screen: SourceIntakeLane
    var location: SourceIntakeLane
    var calendar: SourceIntakeLane
    var safari: SourceIntakeLane
    var watch: SourceIntakeLane
    var obsidian: SourceIntakeLane
    var screenshots: SourceIntakeLane = SourceIntakeLane(total: 0, last: nil)
    var photos: SourceIntakeLane = SourceIntakeLane(total: 0, last: nil)
    var folders: SourceIntakeLane = SourceIntakeLane(total: 0, last: nil)
    var imports: SourceIntakeLane

    static let empty = SourceIntakeSnapshot(
        started: "",
        audio: SourceIntakeLane(total: 0, last: nil),
        screen: SourceIntakeLane(total: 0, last: nil),
        location: SourceIntakeLane(total: 0, last: nil),
        calendar: SourceIntakeLane(total: 0, last: nil),
        safari: SourceIntakeLane(total: 0, last: nil),
        watch: SourceIntakeLane(total: 0, last: nil),
        obsidian: SourceIntakeLane(total: 0, last: nil),
        imports: SourceIntakeLane(total: 0, last: nil)
    )
}

nonisolated enum SourceIntakeLoad: Equatable, Sendable {
    case unreadable
    case ready(SourceIntakeSnapshot)
}

nonisolated struct SourceIntakeReading: Equatable, Sendable {
    var time: Date
    var latitude: Double
    var longitude: Double
    var horizontalAccuracy: Double
    var isFix: Bool
}

nonisolated struct SourceIntakeSafariVisit: Equatable, Sendable {
    var instance: String
    var tab: String
    var url: String
}

nonisolated enum SourceIntakeDurationSource: Equatable, Sendable {
    case audio
    case screen

    var seenLog: SourceIntakeSeenLog {
        switch self {
        case .audio: .audio
        case .screen: .screen
        }
    }
}

nonisolated enum SourceIntakeCalendarGate: Equatable, Sendable {
    case flagOnly(seen: Set<String>)
    case increment(seen: Set<String>)

    var seen: Set<String> {
        switch self {
        case .flagOnly(let seen), .increment(let seen):
            seen
        }
    }
}

nonisolated struct SourceIntakeCalendarLedger: Equatable, Sendable {
    var events: Int
    var seeded: Bool
    var seen: [String]
    var last: Date?
}

/// One install's private intake totals. The file lives in the app group, is excluded from
/// backup, and is never cleared. Callers in other processes share it through the lock file.
///
/// A counted key is never forgotten, so a replay never counts twice. Keys stay in `intake.json`
/// beside the total they were counted with, which commits both in one replace. Once a lane holds
/// `seenTailLimit` of them, the next write first appends them to the lane's seen log and syncs it,
/// then drops them from `intake.json`, so the file a record rewrites stays small.
nonisolated final class SourceIntakeStore: @unchecked Sendable {
    static let directoryName = "SourceIntake"
    static let fileName = "intake.json"
    static let lockName = "intake.lock"
    static let fileVersion = 2
    static let seenTailLimit = 32
    /// Posted after every write, from any process that shares the file, so a pane or page on
    /// screen reads the totals again. It carries nothing: readers load the file.
    static let changedNotificationName = "app.solstone.swift.source-intake.changed"

    let directoryURL: URL
    let timeZone: TimeZone
    var testFailNextReplace = false
    var testLockTimeout = false
    /// Replacements of the file by this instance, for tests of how often it is rewritten.
    private(set) var writeCount = 0
    /// Full disk reads of seen logs by this instance, for tests of the stat-validated cache.
    var seenLogReadCount: Int {
        self.seenLogReads.withLock { $0 }
    }

    private let fileManager: FileManager
    private let seenLogCache = OSAllocatedUnfairLock<[SourceIntakeSeenLog: CachedSeenLog]>(initialState: [:])
    private let seenLogReads = OSAllocatedUnfairLock<Int>(initialState: 0)
    private static let stampFormatters = OSAllocatedUnfairLock(uncheckedState: FormatterPair())

    init(containerRoot: URL, timeZone: TimeZone = .autoupdatingCurrent, fileManager: FileManager = .default) {
        self.directoryURL = containerRoot.appendingPathComponent(Self.directoryName, isDirectory: true)
        self.timeZone = timeZone
        self.fileManager = fileManager
    }

    init(directoryURL: URL, timeZone: TimeZone = .autoupdatingCurrent, fileManager: FileManager = .default) {
        self.directoryURL = directoryURL
        self.timeZone = timeZone
        self.fileManager = fileManager
    }

    var intakeFileURL: URL {
        self.directoryURL.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    var lockFileURL: URL {
        self.directoryURL.appendingPathComponent(Self.lockName, isDirectory: false)
    }

    func load() -> SourceIntakeLoad {
        switch self.loadFile() {
        case .absent:
            return .ready(.empty)
        case .unreadable:
            return .unreadable
        case .ready(let file):
            return .ready(file.snapshot(parse: self.parseStamp))
        }
    }

    func lockFileInode() -> UInt64? {
        let path = self.lockFileURL.path
        guard self.fileManager.fileExists(atPath: path) else { return nil }
        guard let attributes = try? self.fileManager.attributesOfItem(atPath: path),
              let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return number.uint64Value
    }

    @discardableResult
    func recordDuration(source: SourceIntakeDurationSource, segmentID: UUID, duration: TimeInterval, now: Date) -> SourceIntakeResult {
        guard duration > 0 else { return .unchanged }
        let key = segmentID.uuidString.lowercased()
        let seconds = Int(duration.rounded(.down))
        return self.mutate(now: now, create: true) { file, seen in
            var lane = file.lane(source)
            guard try !seen.contains(key, in: source.seenLog, tail: lane.seen) else { return false }
            lane.seen.append(key)
            lane.seconds += max(0, seconds)
            lane.last = self.stamp(now)
            file.setLane(source, lane)
            return true
        }
    }

    @discardableResult
    func recordLocation(segmentID: UUID, readings: [SourceIntakeReading], now: Date) -> SourceIntakeResult {
        let key = segmentID.uuidString.lowercased()
        return self.mutate(now: now, create: true) { file, seen in
            guard try !seen.contains(key, in: .location, tail: file.location.seen) else { return false }
            guard self.foldLocation(readings, into: &file.location) else { return false }
            file.location.seen.append(key)
            return true
        }
    }

    @discardableResult
    func recordSafariVisits(_ visits: [SourceIntakeSafariVisit], now: Date) throws -> SourceIntakeResult {
        let result = self.mutate(now: now, create: true) { file, _ in
            self.foldSafari(visits, now: now, into: &file)
        }
        if result == .lockTimeout {
            throw SourceIntakeError.lockTimeout
        }
        return result
    }

    @discardableResult
    func recordImport(itemID: String, now: Date) -> SourceIntakeResult {
        self.mutate(now: now, create: true) { file, seen in
            guard try !seen.contains(itemID, in: .imports, tail: file.imports.seen) else { return false }
            file.imports.seen.append(itemID)
            file.imports.items += 1
            file.imports.last = self.stamp(now)
            return true
        }
    }

    /// One kept screenshot, counted once per hash. A duplicate or a replay does not add again.
    @discardableResult
    func recordScreenshot(hash: String, now: Date) -> SourceIntakeResult {
        self.mutate(now: now, create: true) { file, seen in
            var lane = file.screenshots ?? CountLane()
            guard try !seen.contains(hash, in: .screenshots, tail: lane.seen) else { return false }
            lane.seen.append(hash)
            lane.items += 1
            lane.last = self.stamp(now)
            file.screenshots = lane
            return true
        }
    }

    /// One library photo copy delivered from this device, counted once per asset ID.
    @discardableResult
    func recordPhoto(assetID: String, now: Date) -> SourceIntakeResult {
        self.mutate(now: now, create: true) { file, seen in
            var lane = file.photos ?? CountLane()
            guard try !seen.contains(assetID, in: .photos, tail: lane.seen) else { return false }
            lane.seen.append(assetID)
            lane.items += 1
            lane.last = self.stamp(now)
            file.photos = lane
            return true
        }
    }

    /// One folder item delivered from this device, counted once per event ID.
    @discardableResult
    func recordFolderItem(eventID: String, now: Date) -> SourceIntakeResult {
        self.recordFolderItems(eventIDs: [eventID], now: now)
    }

    /// Folder items delivered from this device in one batch, counted once per event ID.
    @discardableResult
    func recordFolderItems(eventIDs: [String], now: Date) -> SourceIntakeResult {
        guard !eventIDs.isEmpty else { return .unchanged }
        return self.mutate(now: now, create: true) { file, seen in
            var lane = file.folders ?? CountLane()
            var tailSet = Set(lane.seen)
            var freshCount = 0
            for eventID in eventIDs {
                guard !tailSet.contains(eventID) else { continue }
                guard try !seen.contains(eventID, in: .folders, tail: []) else { continue }
                tailSet.insert(eventID)
                lane.seen.append(eventID)
                freshCount += 1
            }
            guard freshCount > 0 else { return false }
            lane.items += freshCount
            lane.last = self.stamp(now)
            file.folders = lane
            return true
        }
    }

    @discardableResult
    func seedObsidianVault(vaultID: String, seenHashes: [String]) -> SourceIntakeResult {
        let now = Date()
        return self.mutate(now: now, create: true) { file, _ in
            var lane = file.obsidian ?? ObsidianLane()
            guard !lane.seededVaults.contains(vaultID) else { return false }
            lane.seededVaults.append(vaultID)
            for hash in seenHashes {
                if !lane.seen.contains(hash) {
                    lane.seen.append(hash)
                }
            }
            file.obsidian = lane
            return true
        }
    }

    @discardableResult
    func recordObsidianNew(vaultID: String, seenHash: String, now: Date) -> SourceIntakeResult {
        self.mutate(now: now, create: true) { file, _ in
            var lane = file.obsidian ?? ObsidianLane()
            guard !lane.seen.contains(seenHash) else { return false }
            lane.seen.append(seenHash)
            lane.notes += 1
            lane.last = self.stamp(now)
            file.obsidian = lane
            return true
        }
    }

    /// Ordered replay is part of the same locked replacement as the count.
    /// A replayed rename must never remove the seen mark of a later new note
    /// that reused its old path. Operations apply in order in one write, and the
    /// result is how many of them, from the first, are now applied: an operation
    /// out of sequence stops the run, and a failed write applies none.
    func applyObsidianOperations(vaultID: String, operations: [ObsidianUnappliedIntakeOp]) -> Int {
        guard let first = operations.first else { return 0 }
        var accepted = 0
        let result = self.mutate(now: first.intakeTime, create: true) { file, _ in
            accepted = 0
            var lane = file.obsidian ?? ObsidianLane()
            var sequences = lane.appliedSequences ?? [:]
            var seen = Set(lane.seen)
            var changed = false
            for operation in operations {
                let applied = sequences[vaultID, default: 0]
                if operation.sequence <= applied { accepted += 1; continue }
                guard operation.sequence == applied + 1 else { break }
                switch operation.kind {
                case .seed:
                    seen.formUnion(operation.baselineHashes)
                    if !lane.seededVaults.contains(vaultID) { lane.seededVaults.append(vaultID) }
                case .keep:
                    if seen.insert(operation.hash).inserted {
                        lane.notes += 1
                        let stamp = self.stamp(operation.intakeTime)
                        if lane.last.flatMap(self.parseStamp).map({ operation.intakeTime > $0 }) ?? true { lane.last = stamp }
                    }
                case .move:
                    if let previous = operation.previousHash { seen.remove(previous) }
                    seen.insert(operation.hash)
                case .remove:
                    seen.remove(operation.hash)
                }
                sequences[vaultID] = operation.sequence
                accepted += 1
                changed = true
            }
            guard changed else { return false }
            lane.appliedSequences = sequences
            lane.seen = seen.sorted()
            file.obsidian = lane
            return true
        }
        return result == .recorded || result == .unchanged ? accepted : 0
    }

    @discardableResult
    func recordWatch(id: UUID, duration: TimeInterval, lost: Bool, now: Date) -> SourceIntakeResult {
        let key = id.uuidString.lowercased()
        return self.mutate(now: now, create: true) { file, seen in
            guard try !seen.contains(key, in: .watch, tail: file.watch.seen) else { return false }
            file.watch.seen.append(key)
            if lost || duration <= 0 {
                return true
            }
            file.watch.seconds += max(0, Int(duration.rounded(.down)))
            file.watch.last = self.stamp(now)
            return true
        }
    }

    func calendarGate() -> SourceIntakeCalendarGate {
        do {
            return try self.withLock {
                switch self.loadFile() {
                case .absent, .unreadable:
                    return .flagOnly(seen: [])
                case .ready(let file):
                    let seen = try SeenKeys(store: self, file: file).all(.calendar, tail: file.calendar.seen)
                    if file.calendar.seeded {
                        return .increment(seen: seen)
                    }
                    return .flagOnly(seen: seen)
                }
            }
        } catch {
            sourceIntakeLog.error("intake calendar gate skipped")
            return .flagOnly(seen: [])
        }
    }

    /// Read without the lock. The file is read before the log: a write appends to the log before
    /// it drops keys from the file, so this order never misses a key.
    func calendarLedger() -> SourceIntakeCalendarLedger? {
        guard case .ready(let file) = self.loadFile() else { return nil }
        guard let seen = try? SeenKeys(store: self, file: file).all(.calendar, tail: file.calendar.seen) else { return nil }
        return SourceIntakeCalendarLedger(
            events: file.calendar.events,
            seeded: file.calendar.seeded,
            seen: seen.sorted(),
            last: file.calendar.last.flatMap(self.parseStamp)
        )
    }

    func calendarSeen() -> Set<String>? {
        guard let ledger = self.calendarLedger(), ledger.seeded else { return nil }
        return Set(ledger.seen)
    }

    @discardableResult
    func seedCalendar(history: [String], pending: [String], now: Date) -> SourceIntakeResult {
        self.mutate(now: now, create: true) { file, seenKeys in
            guard !file.calendar.seeded else { return false }
            let pendingSet = Set(pending)
            let counted = try seenKeys.all(.calendar, tail: file.calendar.seen)
            let fresh = pendingSet.subtracting(counted).subtracting(Set(history))
            if file.calendar.events > 0 {
                file.calendar.events += fresh.count
            } else {
                file.calendar.events = fresh.count
            }
            if !fresh.isEmpty {
                file.calendar.last = self.stamp(now)
            }
            var seen = Set(file.calendar.seen)
            seen.formUnion(history)
            seen.formUnion(pendingSet)
            file.calendar.seen = seen.sorted()
            file.calendar.seeded = true
            return true
        }
    }

    @discardableResult
    func recordCalendarNew(keys: [String], now: Date) -> SourceIntakeResult {
        do {
            return try self.withLock {
                switch self.loadFile() {
                case .absent, .unreadable:
                    return .flagOnly
                case .ready(var file):
                    guard file.calendar.seeded else { return .flagOnly }
                    let seen = SeenKeys(store: self, file: file)
                    seen.moveFullTails(&file)
                    let fresh = Set(keys).subtracting(try seen.all(.calendar, tail: file.calendar.seen))
                    guard !fresh.isEmpty else { return .unchanged }
                    if self.consumeReplaceFailure() { return .failed }
                    file.calendar.events += fresh.count
                    file.calendar.seen.append(contentsOf: fresh.sorted())
                    file.calendar.last = self.stamp(now)
                    try self.write(file)
                    return .recorded
                }
            }
        } catch SourceIntakeError.lockTimeout {
            sourceIntakeLog.error("intake calendar increment skipped result=lock")
            return .lockTimeout
        } catch SourceIntakeError.seenLogUnreadable {
            sourceIntakeLog.error("intake calendar increment skipped result=unreadable")
            return .skipped
        } catch {
            sourceIntakeLog.error("intake calendar increment skipped result=write")
            return .failed
        }
    }

    private nonisolated enum CursorTime {
        case none
        case time(Date)
        case broken
    }

    private func foldLocation(_ readings: [SourceIntakeReading], into lane: inout LocationLane) -> Bool {
        let initial: Date?
        switch self.cursorTime(lane.cursor) {
        case .broken:
            return false
        case .none:
            initial = nil
        case .time(let time):
            initial = time
        }
        let ordered = readings.sorted { lhs, rhs in
            if lhs.time != rhs.time { return lhs.time < rhs.time }
            return lhs.isFix && !rhs.isFix
        }
        var cursor = lane.cursor
        var acceptedTime = initial
        var added = 0
        var newest: Date?
        for reading in ordered {
            if let acceptedTime, reading.time <= acceptedTime { continue }
            guard Self.accepts(reading) else { continue }
            if let cursor {
                let distance = Self.haversineMetres(
                    lat1: cursor.lat, lon1: cursor.lon, lat2: reading.latitude, lon2: reading.longitude
                )
                if distance > cursor.hAcc && distance > reading.horizontalAccuracy {
                    added += Int(distance.rounded(.down))
                }
            }
            cursor = Cursor(t: self.stamp(reading.time), lat: reading.latitude, lon: reading.longitude, hAcc: reading.horizontalAccuracy)
            acceptedTime = reading.time
            newest = reading.time
        }
        lane.metres += added
        lane.cursor = cursor
        if let newest {
            lane.last = self.stamp(newest)
        }
        return true
    }

    private func cursorTime(_ cursor: Cursor?) -> CursorTime {
        guard let cursor else { return .none }
        guard let time = self.parseStamp(cursor.t) else { return .broken }
        return .time(time)
    }

    private func foldSafari(_ visits: [SourceIntakeSafariVisit], now: Date, into file: inout File) -> Bool {
        var added = 0
        for visit in visits {
            if file.safari.tabs[visit.instance]?[visit.tab] == visit.url { continue }
            file.safari.tabs[visit.instance, default: [:]][visit.tab] = visit.url
            added += 1
        }
        guard added > 0 else { return false }
        file.safari.pages += added
        file.safari.last = self.stamp(now)
        return true
    }

    private static func accepts(_ reading: SourceIntakeReading) -> Bool {
        reading.latitude.isFinite && reading.longitude.isFinite && reading.horizontalAccuracy.isFinite
            && (-90...90).contains(reading.latitude)
            && (-180...180).contains(reading.longitude)
            && reading.horizontalAccuracy >= 0
    }

    static func haversineMetres(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let radius = 6_371_000.0
        let phi1 = lat1 * .pi / 180
        let phi2 = lat2 * .pi / 180
        let deltaPhi = (lat2 - lat1) * .pi / 180
        let deltaLambda = (lon2 - lon1) * .pi / 180
        let a = sin(deltaPhi / 2) * sin(deltaPhi / 2)
            + cos(phi1) * cos(phi2) * sin(deltaLambda / 2) * sin(deltaLambda / 2)
        let c = 2 * atan2(sqrt(a), sqrt(max(0, 1 - a)))
        return radius * c
    }

    private func mutate(now: Date, create: Bool, _ body: (inout File, SeenKeys) throws -> Bool) -> SourceIntakeResult {
        do {
            return try self.withLock {
                switch self.loadFile() {
                case .unreadable:
                    sourceIntakeLog.error("intake count skipped result=unreadable")
                    return .skipped
                case .absent:
                    guard create else { return .flagOnly }
                    var file = File.empty(started: self.localDay(now))
                    let seen = SeenKeys(store: self, file: file)
                    guard try body(&file, seen) else { return .unchanged }
                    if self.consumeReplaceFailure() { return .failed }
                    try self.write(file)
                    return .recorded
                case .ready(var file):
                    let seen = SeenKeys(store: self, file: file)
                    // Only keys an earlier write committed move, before this one adds its own.
                    seen.moveFullTails(&file)
                    guard try body(&file, seen) else { return .unchanged }
                    if self.consumeReplaceFailure() { return .failed }
                    try self.write(file)
                    return .recorded
                }
            }
        } catch SourceIntakeError.lockTimeout {
            sourceIntakeLog.error("intake count skipped result=lock")
            return .lockTimeout
        } catch SourceIntakeError.seenLogUnreadable {
            sourceIntakeLog.error("intake count skipped result=unreadable")
            return .skipped
        } catch {
            sourceIntakeLog.error("intake count skipped result=write")
            return .failed
        }
    }

    func seenLogURL(_ log: SourceIntakeSeenLog) -> URL {
        self.directoryURL.appendingPathComponent(log.fileName, isDirectory: false)
    }

    /// The keys on the log's complete lines, and the length of those lines. A last line without
    /// its newline is an append that did not finish; its keys are still in `intake.json`. A log
    /// shorter than `intake.json` says it committed has lost keys, so it is unreadable.
    fileprivate func readSeenLog(_ log: SourceIntakeSeenLog, committed: Int) throws -> (keys: Set<String>, length: Int) {
        let url = self.seenLogURL(log)
        var st = stat()
        let lstatErrno: Int32 = url.path.withCString { cPath in
            Darwin.lstat(cPath, &st) == 0 ? 0 : errno
        }
        if lstatErrno != 0 {
            self.seenLogCache.withLock { _ = $0.removeValue(forKey: log) }
            if lstatErrno == ENOENT {
                guard committed == 0 else { throw SourceIntakeError.seenLogUnreadable }
                return ([], 0)
            }
            throw SourceIntakeError.seenLogUnreadable
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            self.seenLogCache.withLock { _ = $0.removeValue(forKey: log) }
            throw SourceIntakeError.seenLogUnreadable
        }
        let identity = SeenLogIdentity(st)
        if let cached = self.seenLogCache.withLock({ $0[log] }), cached.identity == identity {
            guard cached.length >= committed else { throw SourceIntakeError.seenLogUnreadable }
            return (cached.keys, cached.length)
        }

        let fd = Darwin.open(url.path, Darwin.O_RDONLY | Darwin.O_NOFOLLOW)
        guard fd >= 0 else {
            self.seenLogCache.withLock { _ = $0.removeValue(forKey: log) }
            throw SourceIntakeError.seenLogUnreadable
        }
        defer { Darwin.close(fd) }

        var pre = stat()
        guard Darwin.fstat(fd, &pre) == 0, (pre.st_mode & S_IFMT) == S_IFREG, pre.st_size >= 0 else {
            self.seenLogCache.withLock { _ = $0.removeValue(forKey: log) }
            throw SourceIntakeError.seenLogUnreadable
        }
        let preIdentity = SeenLogIdentity(pre)

        self.seenLogReads.withLock { $0 += 1 }

        var bytes: [UInt8] = []
        if let expected = Int(exactly: pre.st_size), expected > 0 {
            bytes.reserveCapacity(min(expected, 1_048_576))
        }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let (n, readErrno) = buffer.withUnsafeMutableBytes { raw -> (Int, Int32) in
                let got = Darwin.read(fd, raw.baseAddress, raw.count)
                return (got, got < 0 ? errno : 0)
            }
            if n > 0 {
                bytes.append(contentsOf: buffer[0..<n])
            } else if n == 0 {
                break
            } else if readErrno == EINTR {
                continue
            } else {
                self.seenLogCache.withLock { _ = $0.removeValue(forKey: log) }
                throw SourceIntakeError.seenLogUnreadable
            }
        }

        var post = stat()
        guard Darwin.fstat(fd, &post) == 0 else {
            self.seenLogCache.withLock { _ = $0.removeValue(forKey: log) }
            throw SourceIntakeError.seenLogUnreadable
        }
        let postIdentity = SeenLogIdentity(post)

        let length = bytes.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        guard length >= committed else {
            self.seenLogCache.withLock { _ = $0.removeValue(forKey: log) }
            throw SourceIntakeError.seenLogUnreadable
        }
        var keys = Set<String>()
        if length > 0 {
            // Every line ends in a newline, so an empty line is an empty key, not a gap.
            for line in bytes[..<(length - 1)].split(separator: 0x0A, omittingEmptySubsequences: false) {
                keys.insert(Self.unescapeSeenKey(String(decoding: line, as: UTF8.self)))
            }
        }
        if preIdentity == postIdentity, Int64(bytes.count) == pre.st_size {
            let cached = CachedSeenLog(identity: preIdentity, length: length, keys: keys)
            self.seenLogCache.withLock { $0[log] = cached }
        }
        return (keys, length)
    }

    /// Appends whole lines after the last complete one and syncs them to storage, so they are
    /// durable before a later replace of `intake.json` drops the same keys.
    @discardableResult
    fileprivate func appendSeenLog(
        _ log: SourceIntakeSeenLog,
        keys: [String],
        after length: Int,
        priorKeys: Set<String>? = nil
    ) throws -> Int {
        self.seenLogCache.withLock { _ = $0.removeValue(forKey: log) }
        let url = self.seenLogURL(log)
        let fd = Darwin.open(url.path, Darwin.O_WRONLY | Darwin.O_CREAT | Darwin.O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(fd) }
        guard Darwin.ftruncate(fd, off_t(length)) == 0, Darwin.lseek(fd, off_t(length), Darwin.SEEK_SET) >= 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let bytes = Array(keys.map { Self.escapeSeenKey($0) + "\n" }.joined().utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR { continue }
                throw CocoaError(.fileWriteUnknown)
            }
            offset += written
        }
        if Darwin.fcntl(fd, F_FULLFSYNC) != 0, Darwin.fsync(fd) != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
        let newLength = length + bytes.count
        try? self.fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        var logURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? logURL.setResourceValues(values)
        if let prior = priorKeys {
            var after = stat()
            if Darwin.fstat(fd, &after) == 0,
               (after.st_mode & S_IFMT) == S_IFREG,
               Int64(newLength) == after.st_size
            {
                let cached = CachedSeenLog(
                    identity: SeenLogIdentity(after),
                    length: newLength,
                    keys: prior.union(keys)
                )
                self.seenLogCache.withLock { $0[log] = cached }
            }
        }
        return newLength
    }

    fileprivate func syncSeenLog(_ log: SourceIntakeSeenLog) throws {
        let fd = Darwin.open(self.seenLogURL(log).path, Darwin.O_RDONLY | Darwin.O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(fd) }
        if Darwin.fcntl(fd, F_FULLFSYNC) != 0, Darwin.fsync(fd) != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// A line holds one key, so a backslash, newline or carriage return in a key is escaped.
    static func escapeSeenKey(_ key: String) -> String {
        guard key.unicodeScalars.contains(where: { $0 == "\\" || $0 == "\n" || $0 == "\r" }) else { return key }
        var out = String.UnicodeScalarView()
        for scalar in key.unicodeScalars {
            switch scalar {
            case "\\": out.append(contentsOf: "\\\\".unicodeScalars)
            case "\n": out.append(contentsOf: "\\n".unicodeScalars)
            case "\r": out.append(contentsOf: "\\r".unicodeScalars)
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    static func unescapeSeenKey(_ line: String) -> String {
        guard line.unicodeScalars.contains("\\") else { return line }
        var out = String.UnicodeScalarView()
        var escaped = false
        for scalar in line.unicodeScalars {
            if escaped {
                switch scalar {
                case "n": out.append("\n")
                case "r": out.append("\r")
                default: out.append(scalar)
                }
                escaped = false
            } else if scalar == "\\" {
                escaped = true
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    private func consumeReplaceFailure() -> Bool {
        guard self.testFailNextReplace else { return false }
        self.testFailNextReplace = false
        return true
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        if self.testLockTimeout {
            self.testLockTimeout = false
            throw SourceIntakeError.lockTimeout
        }
        try self.ensureDirectory()
        let fd = Darwin.open(self.lockFileURL.path, Darwin.O_RDWR | Darwin.O_CREAT, 0o644)
        guard fd >= 0 else { throw SourceIntakeError.lockTimeout }
        defer { Darwin.close(fd) }
        let deadline = Date().addingTimeInterval(2)
        while sourceIntakeFlock(fd, Darwin.LOCK_EX | Darwin.LOCK_NB) != 0 {
            if Date() >= deadline {
                throw SourceIntakeError.lockTimeout
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        defer { _ = sourceIntakeFlock(fd, Darwin.LOCK_UN) }
        return try body()
    }

    private func ensureDirectory() throws {
        try self.fileManager.createDirectory(
            at: self.directoryURL,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        var directory = self.directoryURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let lock = self.lockFileURL
        if !self.fileManager.fileExists(atPath: lock.path) {
            guard self.fileManager.createFile(atPath: lock.path, contents: Data()) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        var lockURL = lock
        try lockURL.setResourceValues(values)
    }

    private func write(_ file: File) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var file = file
        file.version = Self.fileVersion
        file.sortSeen()
        let data = try encoder.encode(file)
        let temp = self.directoryURL.appendingPathComponent(".intake-write-\(UUID().uuidString).tmp")
        try data.write(to: temp, options: .atomic)
        do {
            if self.fileManager.fileExists(atPath: self.intakeFileURL.path) {
                _ = try self.fileManager.replaceItemAt(self.intakeFileURL, withItemAt: temp)
            } else {
                try self.fileManager.moveItem(at: temp, to: self.intakeFileURL)
            }
        } catch {
            try? self.fileManager.removeItem(at: temp)
            throw error
        }
        self.writeCount += 1
        try? self.fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: self.intakeFileURL.path
        )
        var written = self.intakeFileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try written.setResourceValues(values)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(Self.changedNotificationName as CFString),
            nil,
            nil,
            true
        )
    }

    private nonisolated enum Loaded {
        case absent
        case unreadable
        case ready(File)
    }

    private func loadFile() -> Loaded {
        let url = self.intakeFileURL
        guard self.fileManager.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return .unreadable }
        // Version 1 kept every key inline; it reads the same, and its keys move to the logs as it fills.
        guard let file = try? JSONDecoder().decode(File.self, from: data), (1...Self.fileVersion).contains(file.version) else {
            return .unreadable
        }
        guard self.stampsReadable(file) else { return .unreadable }
        return .ready(file)
    }

    /// A present stamp that is not a time makes the whole file unreadable. The bytes stay as they are.
    private func stampsReadable(_ file: File) -> Bool {
        let stamps = [
            file.audio.last, file.screen.last, file.location.last, file.calendar.last,
            file.safari.last, file.watch.last, file.imports.last, file.obsidian?.last,
            file.screenshots?.last, file.photos?.last, file.location.cursor?.t,
        ]
        for stamp in stamps {
            if let stamp, self.parseStamp(stamp) == nil { return false }
        }
        return true
    }

    private func localDay(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = self.timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }

    private func stamp(_ date: Date) -> String {
        Self.stampFormatters.withLockUnchecked { $0.fractional.string(from: date) }
    }

    private func parseStamp(_ string: String) -> Date? {
        Self.stampFormatters.withLockUnchecked { formatters in
            formatters.fractional.date(from: string) ?? formatters.whole.date(from: string)
        }
    }
}

nonisolated private extension SourceIntakeStore {
    nonisolated struct SeenLogIdentity: Equatable, Sendable {
        var dev: dev_t
        var ino: ino_t
        var mode: mode_t
        var size: off_t
        var mtimeSec: Int
        var mtimeNsec: Int
        var ctimeSec: Int
        var ctimeNsec: Int

        init(_ st: stat) {
            self.dev = st.st_dev
            self.ino = st.st_ino
            self.mode = st.st_mode
            self.size = st.st_size
            self.mtimeSec = st.st_mtimespec.tv_sec
            self.mtimeNsec = st.st_mtimespec.tv_nsec
            self.ctimeSec = st.st_ctimespec.tv_sec
            self.ctimeNsec = st.st_ctimespec.tv_nsec
        }
    }

    nonisolated struct CachedSeenLog: Sendable {
        var identity: SeenLogIdentity
        var length: Int
        var keys: Set<String>
    }

    nonisolated struct FormatterPair {
        let fractional: ISO8601DateFormatter
        let whole: ISO8601DateFormatter

        init() {
            let utc = TimeZone(secondsFromGMT: 0)
            let fractional = ISO8601DateFormatter()
            fractional.timeZone = utc
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.fractional = fractional

            let whole = ISO8601DateFormatter()
            whole.timeZone = utc
            whole.formatOptions = [.withInternetDateTime]
            self.whole = whole
        }
    }

    nonisolated struct File: Codable {
        var version: Int
        var started: String
        var audio: DurationLane
        var screen: DurationLane
        var location: LocationLane
        var calendar: CalendarLane
        var safari: SafariLane
        var watch: DurationLane
        var imports: CountLane
        var obsidian: ObsidianLane?
        var screenshots: CountLane?
        var photos: CountLane?
        var folders: CountLane?
        /// Bytes of each lane's seen log this file's keys were moved into, by lane.
        var seenLogs: [String: Int]?

        nonisolated enum CodingKeys: String, CodingKey {
            case version
            case started
            case audio
            case screen
            case location
            case calendar
            case safari
            case watch
            case imports = "import"
            case obsidian
            case screenshots
            case photos
            case folders
            case seenLogs = "seen_logs"
        }

        init(
            version: Int,
            started: String,
            audio: DurationLane,
            screen: DurationLane,
            location: LocationLane,
            calendar: CalendarLane,
            safari: SafariLane,
            watch: DurationLane,
            imports: CountLane,
            obsidian: ObsidianLane? = nil,
            screenshots: CountLane? = nil,
            photos: CountLane? = nil,
            folders: CountLane? = nil
        ) {
            self.version = version
            self.started = started
            self.audio = audio
            self.screen = screen
            self.location = location
            self.calendar = calendar
            self.safari = safari
            self.watch = watch
            self.imports = imports
            self.obsidian = obsidian
            self.screenshots = screenshots
            self.photos = photos
            self.folders = folders
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.version = try container.decode(Int.self, forKey: .version)
            self.started = try container.decode(String.self, forKey: .started)
            self.audio = try container.decode(DurationLane.self, forKey: .audio)
            self.screen = try container.decode(DurationLane.self, forKey: .screen)
            self.location = try container.decode(LocationLane.self, forKey: .location)
            self.calendar = try container.decode(CalendarLane.self, forKey: .calendar)
            self.safari = try container.decode(SafariLane.self, forKey: .safari)
            self.watch = try container.decode(DurationLane.self, forKey: .watch)
            self.imports = try container.decode(CountLane.self, forKey: .imports)
            self.obsidian = try container.decodeIfPresent(ObsidianLane.self, forKey: .obsidian)
            self.screenshots = try container.decodeIfPresent(CountLane.self, forKey: .screenshots)
            self.photos = try container.decodeIfPresent(CountLane.self, forKey: .photos)
            self.folders = try container.decodeIfPresent(CountLane.self, forKey: .folders)
            self.seenLogs = try container.decodeIfPresent([String: Int].self, forKey: .seenLogs)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(self.version, forKey: .version)
            try container.encode(self.started, forKey: .started)
            try container.encode(self.audio, forKey: .audio)
            try container.encode(self.screen, forKey: .screen)
            try container.encode(self.location, forKey: .location)
            try container.encode(self.calendar, forKey: .calendar)
            try container.encode(self.safari, forKey: .safari)
            try container.encode(self.watch, forKey: .watch)
            try container.encode(self.imports, forKey: .imports)
            if let obsidian {
                try container.encode(obsidian, forKey: .obsidian)
            }
            if let screenshots {
                try container.encode(screenshots, forKey: .screenshots)
            }
            if let photos {
                try container.encode(photos, forKey: .photos)
            }
            if let folders {
                try container.encode(folders, forKey: .folders)
            }
            if let seenLogs {
                try container.encode(seenLogs, forKey: .seenLogs)
            }
        }

        static func empty(started: String) -> File {
            File(
                version: SourceIntakeStore.fileVersion,
                started: started,
                audio: DurationLane(),
                screen: DurationLane(),
                location: LocationLane(),
                calendar: CalendarLane(),
                safari: SafariLane(),
                watch: DurationLane(),
                imports: CountLane(),
                obsidian: nil
            )
        }

        mutating func sortSeen() {
            self.audio.seen.sort()
            self.screen.seen.sort()
            self.location.seen.sort()
            self.calendar.seen.sort()
            self.watch.seen.sort()
            self.imports.seen.sort()
            self.obsidian?.seen.sort()
            self.obsidian?.seededVaults.sort()
            self.screenshots?.seen.sort()
            self.photos?.seen.sort()
            self.folders?.seen.sort()
        }

        /// The keys of a lane still held in this file rather than its log.
        func tail(_ log: SourceIntakeSeenLog) -> [String] {
            switch log {
            case .audio: self.audio.seen
            case .screen: self.screen.seen
            case .location: self.location.seen
            case .watch: self.watch.seen
            case .imports: self.imports.seen
            case .screenshots: self.screenshots?.seen ?? []
            case .photos: self.photos?.seen ?? []
            case .folders: self.folders?.seen ?? []
            case .calendar: self.calendar.seen
            }
        }

        mutating func setTail(_ log: SourceIntakeSeenLog, _ keys: [String]) {
            switch log {
            case .audio: self.audio.seen = keys
            case .screen: self.screen.seen = keys
            case .location: self.location.seen = keys
            case .watch: self.watch.seen = keys
            case .imports: self.imports.seen = keys
            case .screenshots: self.screenshots?.seen = keys
            case .photos: self.photos?.seen = keys
            case .folders: self.folders?.seen = keys
            case .calendar: self.calendar.seen = keys
            }
        }

        func lane(_ source: SourceIntakeDurationSource) -> DurationLane {
            switch source {
            case .audio: self.audio
            case .screen: self.screen
            }
        }

        mutating func setLane(_ source: SourceIntakeDurationSource, _ lane: DurationLane) {
            switch source {
            case .audio: self.audio = lane
            case .screen: self.screen = lane
            }
        }

        func snapshot(parse: (String) -> Date?) -> SourceIntakeSnapshot {
            SourceIntakeSnapshot(
                started: self.started,
                audio: self.audio.lane(parse: parse),
                screen: self.screen.lane(parse: parse),
                location: self.location.lane(parse: parse),
                calendar: SourceIntakeLane(total: self.calendar.events, last: self.calendar.last.flatMap(parse)),
                safari: SourceIntakeLane(total: self.safari.pages, last: self.safari.last.flatMap(parse)),
                watch: self.watch.lane(parse: parse),
                obsidian: SourceIntakeLane(total: self.obsidian?.notes ?? 0, last: self.obsidian?.last.flatMap(parse)),
                screenshots: SourceIntakeLane(total: self.screenshots?.items ?? 0, last: self.screenshots?.last.flatMap(parse)),
                photos: SourceIntakeLane(total: self.photos?.items ?? 0, last: self.photos?.last.flatMap(parse)),
                folders: SourceIntakeLane(total: self.folders?.items ?? 0, last: self.folders?.last.flatMap(parse)),
                imports: SourceIntakeLane(total: self.imports.items, last: self.imports.last.flatMap(parse))
            )
        }
    }

    /// Membership in a lane's counted keys, for one locked pass: the tail in `intake.json` and the
    /// lane's log together. Each log is read at most once per pass, and only when asked about.
    nonisolated final class SeenKeys {
        private let store: SourceIntakeStore
        private let committed: [String: Int]
        private var logged: [SourceIntakeSeenLog: (keys: Set<String>, length: Int)] = [:]

        init(store: SourceIntakeStore, file: File) {
            self.store = store
            self.committed = file.seenLogs ?? [:]
        }

        func contains(_ key: String, in log: SourceIntakeSeenLog, tail: [String]) throws -> Bool {
            if tail.contains(key) { return true }
            return try self.read(log).keys.contains(key)
        }

        func all(_ log: SourceIntakeSeenLog, tail: [String]) throws -> Set<String> {
            try self.read(log).keys.union(tail)
        }

        /// Appends every lane tail that reached the limit to its log, then empties it in `file`.
        /// Every key here was committed with its count by an earlier write. If the replace that
        /// follows never lands, the keys are in both places, which counts nothing twice. A lane
        /// whose log cannot take them keeps them in `file` and blocks no other lane.
        func moveFullTails(_ file: inout File) {
            for log in SourceIntakeSeenLog.allCases {
                let tail = file.tail(log)
                guard tail.count >= SourceIntakeStore.seenTailLimit else { continue }
                do {
                    let current = try self.read(log)
                    var fresh: [String] = []
                    var adding = Set<String>()
                    for key in tail where !current.keys.contains(key) && adding.insert(key).inserted {
                        fresh.append(key)
                    }
                    var length = current.length
                    if !fresh.isEmpty {
                        self.logged[log] = nil
                        length = try self.store.appendSeenLog(log, keys: fresh, after: current.length, priorKeys: current.keys)
                    } else if length > 0 {
                        // Lines an earlier pass wrote may never have reached storage if its
                        // sync failed, so sync them before the file stops holding these keys.
                        try self.store.syncSeenLog(log)
                    }
                    self.logged[log] = (current.keys.union(adding), length)
                    file.setTail(log, [])
                    // Committed with the replace that drops the tail, never ahead of the log.
                    file.seenLogs = (file.seenLogs ?? [:]).merging([log.rawValue: length]) { _, new in new }
                } catch {
                    sourceIntakeLog.error("intake seen log move skipped lane=\(log.rawValue, privacy: .public)")
                }
            }
        }

        private func read(_ log: SourceIntakeSeenLog) throws -> (keys: Set<String>, length: Int) {
            if let cached = self.logged[log] { return cached }
            let loaded = try self.store.readSeenLog(log, committed: self.committed[log.rawValue] ?? 0)
            self.logged[log] = loaded
            return loaded
        }
    }

    nonisolated struct DurationLane: Codable {
        var seconds: Int = 0
        var last: String?
        var seen: [String] = []

        func lane(parse: (String) -> Date?) -> SourceIntakeLane {
            SourceIntakeLane(total: self.seconds, last: self.last.flatMap(parse))
        }
    }

    nonisolated struct LocationLane: Codable {
        var metres: Int = 0
        var last: String?
        var seen: [String] = []
        var cursor: Cursor?

        func lane(parse: (String) -> Date?) -> SourceIntakeLane {
            SourceIntakeLane(total: self.metres, last: self.last.flatMap(parse))
        }
    }

    nonisolated struct Cursor: Codable {
        var t: String
        var lat: Double
        var lon: Double
        var hAcc: Double
    }

    nonisolated struct CalendarLane: Codable {
        var events: Int = 0
        var last: String?
        var seen: [String] = []
        var seeded: Bool = false
    }

    nonisolated struct SafariLane: Codable {
        var pages: Int = 0
        var last: String?
        var tabs: [String: [String: String]] = [:]
    }

    nonisolated struct CountLane: Codable {
        var items: Int = 0
        var last: String?
        var seen: [String] = []
    }

    nonisolated struct ObsidianLane: Codable {
        var notes: Int = 0
        var last: String?
        var seen: [String] = []
        var seededVaults: [String] = []
        var appliedSequences: [String: UInt64]? = nil

        enum CodingKeys: String, CodingKey {
            case notes
            case last
            case seen
            case seededVaults = "seeded_vaults"
            case appliedSequences = "applied_sequences"
        }
    }
}
