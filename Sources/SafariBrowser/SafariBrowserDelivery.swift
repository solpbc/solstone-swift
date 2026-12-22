// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import CryptoKit
import Darwin
import os
import SolstonePhotosCore

actor SafariBrowserSourceGate: TransferSourceGate {
    let calendar: CalendarCapabilityGate
    let obsidian: (any TransferSourceGate)?
    let screenshots: (any TransferSourceGate)?
    let photos: (any TransferSourceGate)?
    let watchGlow: (any TransferSourceGate)?

    init(
        calendar: CalendarCapabilityGate,
        obsidian: (any TransferSourceGate)? = nil,
        screenshots: (any TransferSourceGate)? = nil,
        photos: (any TransferSourceGate)? = nil,
        watchGlow: (any TransferSourceGate)? = nil
    ) {
        self.calendar = calendar
        self.obsidian = obsidian
        self.screenshots = screenshots
        self.photos = photos
        self.watchGlow = watchGlow
    }

    func admits(manifest: TransferManifest, endpoint: TransferResolvedEndpoint) async -> Bool {
        if manifest.sourceKey == "browser" {
            do { return try SafariBrowserStore().admitsDispatch() }
            catch { return false }
        }
        if let watchGlow, manifest.sourceKey == "glow", manifest.isWatchGlow {
            return await watchGlow.admits(manifest: manifest, endpoint: endpoint)
        }
        if let obsidian, manifest.sourceKey == "obsidian" {
            return await obsidian.admits(manifest: manifest, endpoint: endpoint)
        }
        // Before the calendar gate: that gate admits every source it does not know.
        if let screenshots, manifest.sourceKey == ScreenshotsWire.sourceKey {
            return await screenshots.admits(manifest: manifest, endpoint: endpoint)
        }
        if let photos, manifest.sourceKey == PhotosLibraryWire.sourceKey {
            return await photos.admits(manifest: manifest, endpoint: endpoint)
        }
        return await self.calendar.admits(manifest: manifest, endpoint: endpoint)
    }
}

/// Decides whether the app's Safari pass has anything to do. The app runs the pass every
/// few seconds for as long as it runs, and opening the store writes to disk even when
/// nothing has changed. So the pass opens the store only when the store's files, the
/// confirmation the app publishes, or what the send queue holds for Safari have moved
/// since the last pass that ran.
@MainActor
final class SafariPassGate {
    private struct FileState: Equatable, Sendable {
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let inode: UInt64
    }

    private struct Key: Equatable, Sendable {
        let files: [FileState?]
        let confirmed: Bool
        let queued: Int
    }

    private let rootURL: @Sendable () throws -> URL
    private var last: Key?

    init(rootURL: @escaping @Sendable () throws -> URL = { SafariBrowserStore.root(inContainer: try AppGroupContainer.rootURL()) }) {
        self.rootURL = rootURL
    }

    /// Uses POSIX `stat` for a single syscall with nanosecond mtime and inode fidelity.
    /// Returns `nil` when any `stat` fails with an error other than `ENOENT`, so callers
    /// fail open instead of caching a transient container error as "file absent".
    private nonisolated static func probeFiles(in root: URL) -> [FileState?]? {
        let name = SafariBrowserStore.databaseFilename
        var states: [FileState?] = []
        states.reserveCapacity(2)
        for file in [name, name + "-wal"] {
            let path = root.appendingPathComponent(file, isDirectory: false).path
            var st = stat()
            let rc: Int32 = path.withCString { cPath in
                lstat(cPath, &st) == 0 ? 0 : errno
            }
            if rc == 0 {
                states.append(FileState(
                    size: Int64(st.st_size),
                    modifiedSeconds: st.st_mtimespec.tv_sec,
                    modifiedNanoseconds: st.st_mtimespec.tv_nsec,
                    inode: st.st_ino
                ))
            } else if rc == ENOENT {
                states.append(nil)
            } else {
                return nil
            }
        }
        return states
    }

    /// Runs container resolution and POSIX `stat` probes off `@MainActor`.
    /// When it answers yes, this pass becomes the one the next call compares against.
    func shouldRunAsync(confirmed: Bool, queued: Int) async -> Bool {
        guard !Task.isCancelled else { return false }
        let rootURL = self.rootURL
        let files: [FileState?]? = await Task.detached(priority: .utility) {
            guard let root = try? rootURL() else { return nil }
            return Self.probeFiles(in: root)
        }.value
        guard !Task.isCancelled else { return false }
        return self.evaluate(files: files, confirmed: confirmed, queued: queued)
    }

    /// When it answers yes, this pass becomes the one the next call compares against.
    func shouldRun(confirmed: Bool, queued: Int) -> Bool {
        guard let root = try? self.rootURL(),
              let files = Self.probeFiles(in: root) else {
            self.last = nil
            return true
        }
        return self.evaluate(files: files, confirmed: confirmed, queued: queued)
    }

    private func evaluate(files: [FileState?]?, confirmed: Bool, queued: Int) -> Bool {
        guard let files else {
            self.last = nil
            return true
        }
        let key = Key(files: files, confirmed: confirmed, queued: queued)
        guard key != self.last else { return false }
        self.last = key
        return true
    }

    /// A pass that failed runs again at the next call.
    func forget() {
        self.last = nil
    }
}

/// Serializes Safari extension capture authority writes across synchronous revocations
/// (unpair / re-pair) and off-main enable/periodic syncs, using a monotonic epoch so a
/// slow off-main `true` write can never overwrite a newer synchronous `false` revocation.
nonisolated final class SafariAuthorityCoordinator: @unchecked Sendable {
    private let epochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let writeLock = NSLock()
    private let writeConfirmed: @Sendable (Bool) throws -> Void
    private let beforeAcquireWriteLock: (@Sendable () -> Void)?

    init(
        writeConfirmed: @escaping @Sendable (Bool) throws -> Void = { confirmed in
            try SafariBrowserStore().setConfirmed(confirmed)
        },
        beforeAcquireWriteLock: (@Sendable () -> Void)? = nil
    ) {
        self.writeConfirmed = writeConfirmed
        self.beforeAcquireWriteLock = beforeAcquireWriteLock
    }

    func publishSync(_ confirmed: Bool) throws {
        let myEpoch = self.epochLock.withLock { epoch -> UInt64 in
            epoch &+= 1
            return epoch
        }
        self.writeLock.lock()
        defer { self.writeLock.unlock() }
        guard self.epochLock.withLock({ $0 == myEpoch }) else { return }
        try self.writeConfirmed(confirmed)
    }

    /// Bumps the epoch synchronously before returning the detached write task, so a
    /// synchronous revocation arriving before the task runs always receives a higher epoch.
    @discardableResult
    func enqueuePublish(_ confirmed: Bool) -> Task<Bool, Never> {
        let myEpoch = self.epochLock.withLock { epoch -> UInt64 in
            epoch &+= 1
            return epoch
        }
        return Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return false }
            self.beforeAcquireWriteLock?()
            return self.writeIfCurrent(epoch: myEpoch, confirmed: confirmed)
        }
    }

    private func writeIfCurrent(epoch myEpoch: UInt64, confirmed: Bool) -> Bool {
        self.writeLock.lock()
        defer { self.writeLock.unlock() }
        guard self.epochLock.withLock({ $0 == myEpoch }) else { return false }
        do {
            try self.writeConfirmed(confirmed)
            return true
        } catch {
            Logger(subsystem: "app.solstone.swift", category: "app-config")
                .error("Safari authority write failed; retried on next sync")
            return false
        }
    }

    func publishAsync(_ confirmed: Bool) async -> Bool {
        await self.enqueuePublish(confirmed).value
    }
}

nonisolated enum SafariBrowserDelivery {
    nonisolated struct BrowserQueueSummary: Equatable, Sendable {
        let queuedBytes: Int
        let hasQueuedItems: Bool
    }

    /// Summarizes Safari items in the send queue in one pass: total held bytes for status
    /// reporting and whether any item is actually `.queued` (eligible for `kick()`).
    static func queueSummary(engine: TransferEngine) async -> BrowserQueueSummary {
        let items = await engine.itemSnapshots(sourceKey: "browser")
        let bytes = items.reduce(0) { $0 + $1.manifest.payloadParts.reduce(0) { $0 + ($1.byteCount ?? 0) } }
        let hasQueued = items.contains { $0.state == .queued }
        return BrowserQueueSummary(queuedBytes: bytes, hasQueuedItems: hasQueued)
    }

    /// What the send queue still holds for Safari.
    static func queuedBytes(engine: TransferEngine) async -> Int {
        await self.queueSummary(engine: engine).queuedBytes
    }

    /// Returns false when the store could not be read or written, so the caller tries again.
    @discardableResult
    static func drain(engine: TransferEngine, store suppliedStore: SafariBrowserStore? = nil,
                      beforeAdoption: (@Sendable () throws -> Void)? = nil) async -> Bool {
        await Task.detached(priority: .utility) {
            do {
                let store = try suppliedStore ?? SafariBrowserStore()
                for period in try store.prepareHandoffs() {
                    guard let id = UUID(uuidString: period.id) else { throw SafariBrowserError.storage }
                    let zone = TimeZone(identifier: period.zone) ?? TimeZone(secondsFromGMT: 0)!
                    let start = Date(timeIntervalSince1970: period.started.rounded(.down))
                    let duration = max(1, Int(ceil(period.ended - start.timeIntervalSince1970)))
                    let dayFormat = DateFormatter()
                    dayFormat.locale = Locale(identifier: "en_US_POSIX")
                    dayFormat.calendar = Calendar(identifier: .gregorian)
                    dayFormat.timeZone = zone
                    dayFormat.dateFormat = "yyyyMMdd"
                    let day = dayFormat.string(from: start)
                    dayFormat.dateFormat = "HHmmss"
                    let segment = "\(dayFormat.string(from: start))_\(duration)"
                    let filename = "browser_pages.jsonl"
                    let sha = SHA256.hash(data: period.payload).map { String(format: "%02x", $0) }.joined()
                    let manifest = TransferManifest(itemID: id, source: "browser", createdAt: start,
                        priority: TransferPriorityInputs(basePriority: .low, sourceKey: "browser"),
                        payloadParts: [TransferPayloadPartDescriptor(partID: "browser", kind: .file,
                            relativePath: filename, filename: filename, contentType: "application/x-ndjson",
                            byteCount: period.payload.count, contentHash: sha)],
                        endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
                        observerIngest: TransferObserverIngestMetadata(platform: "ios", segment: segment,
                            day: day, startedAt: start, durationS: Double(duration), sources: ["browser"],
                            ingestProtocolVersion: 3, tz: zone.identifier, utcOffsetSeconds: zone.secondsFromGMT(for: start)))
                    let stage = store.root.appendingPathComponent("handoff-\(period.id).jsonl")
                    try period.payload.write(to: stage, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    defer { try? FileManager().removeItem(at: stage) }
                    _ = try await engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: ["browser": stage])
                    try beforeAdoption?()
                    try store.adopt(id: period.id)
                }
                await engine.kick()
                // Status only: what the send queue still holds for this source.
                try store.setQueuedBytes(await self.queuedBytes(engine: engine))
                return true
            } catch {
                Logger(subsystem: "app.solstone.swift", category: "safari").error("Safari handoff waits for storage recovery")
                return false
            }
        }.value
    }
}
