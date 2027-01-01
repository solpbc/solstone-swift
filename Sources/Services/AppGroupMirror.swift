// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import Observation
import WidgetKit
import os

nonisolated private let appGroupMirrorLog = Logger(subsystem: "app.solstone.swift", category: "app-group-mirror")

@MainActor
@Observable
final class AppGroupMirror {
    nonisolated struct PairingSnapshot: Codable, Equatable, Sendable {
        let journalName: String?
        let isPaired: Bool
        // An interrupted comparison is not a pairing. Older snapshots omit this field.
        var pendingKeyedMark: Bool? = nil
        // Opaque, stable across launches. The displayed mark can be absent on launch.
        var identity: String? = nil
    }

    nonisolated enum MicrophonePermissionSnapshot: Codable, Equatable, Sendable {
        case granted
        case undetermined
        case denied
    }

    nonisolated enum SessionState: Codable, Equatable, Sendable {
        case notLive
        case live(mode: ObserverMode, startedAt: Date)
    }

    nonisolated struct Snapshot: Equatable, Sendable {
        static let currentSchemaVersion = 1
        static let maximumAge: Duration = .seconds(60)
        static let activeSessionHeartbeatInterval: Duration = .seconds(30)
        static let fileName = "observer-status.json"

        var schemaVersion: Int
        var writtenAt: Date
        var pairing: PairingSnapshot
        var microphonePermission: MicrophonePermissionSnapshot?
        var session: SessionState
        var sourceStates: [SourceKind: SourceState]
        var backlogCount: Int
        var backlogKnown: Bool = true
        // Only Home measures this. A recording heartbeat or control can carry it forward.
        var countedAt: Date? = nil
        var backlogMinimum: Bool = false
        var hasPendingFolderFiles: Bool = false
        /// Only the app can tell. Without its word, as in a file from before it was written here, a widget
        /// says "connected".
        var canSayCaughtUp: Bool = false
        var awaitingMarkConfirmation: Bool = false
    }

    nonisolated enum StorageError: Error, Equatable, Sendable {
        case containerUnavailable
        case encodingFailed
        case writeFailed
    }

    private nonisolated static let ioLock = OSAllocatedUnfairLock<Void>(initialState: ())
    private nonisolated static let heartbeatQueue = DispatchQueue(
        label: "app.solstone.swift.app-group-mirror.heartbeat",
        qos: .utility
    )

    nonisolated private let rootURLProvider: @Sendable () throws -> URL
    nonisolated private let now: @Sendable () -> Date
    nonisolated private let reloadTimelines: @Sendable () -> Void

    init(
        rootURLProvider: @escaping @Sendable () throws -> URL = { try AppGroupContainer.rootURL() },
        now: @escaping @Sendable () -> Date = Date.init,
        reloadTimelines: @escaping @Sendable () -> Void = { WidgetCenter.shared.reloadAllTimelines() }
    ) {
        self.rootURLProvider = rootURLProvider
        self.now = now
        self.reloadTimelines = reloadTimelines
    }

    /// A missing, unreadable, malformed, or stale file is one uniform unknown.
    func snapshot() -> Snapshot? {
        Self.ioLock.withLock {
            let now = self.now()
            guard let snapshot = Self.readStoredSnapshotLocked(rootURLProvider: self.rootURLProvider),
                  Self.isFresh(snapshot, now: now)
            else {
                return nil
            }
            return snapshot
        }
    }

    /// Pairing changes are written explicitly. The last count is useful through
    /// a night away, but a recording or source indicator needs a recent sample.
    func widgetSnapshot() -> Snapshot? {
        guard let stored = self.latestStoredSnapshot() else { return nil }
        var snapshot = stored.snapshot
        if !stored.isFresh {
            snapshot.session = .notLive
            snapshot.sourceStates = [:]
        }
        if let countedAt = snapshot.countedAt {
            if self.now().timeIntervalSince(countedAt) <= 24 * 60 * 60 { return snapshot }
        } else if stored.isFresh {
            return snapshot
        }
        snapshot.backlogKnown = false
        snapshot.backlogMinimum = false
        snapshot.countedAt = nil
        return snapshot
    }

    /// Returns the stored snapshot together with its freshness verdict without discarding
    /// snapshots past `Snapshot.maximumAge`. Controls use this so an idle or closed app
    /// stays activatable while still treating any stale `.live` session as off.
    func latestStoredSnapshot() -> (snapshot: Snapshot, isFresh: Bool)? {
        Self.ioLock.withLock {
            guard let snapshot = Self.readStoredSnapshotLocked(rootURLProvider: self.rootURLProvider) else {
                return nil
            }
            return (snapshot, Self.isFresh(snapshot, now: self.now()))
        }
    }

    @discardableResult
    func writePairing(journalName: String?, identity: String? = nil) -> Result<Void, StorageError> {
        self.writePairingState(PairingSnapshot(journalName: journalName, isPaired: true, identity: identity))
    }

    @discardableResult
    func clearPairing() -> Result<Void, StorageError> {
        self.writeUnpaired(pendingKeyedMark: false)
    }

    @discardableResult
    func writeUnpaired(pendingKeyedMark: Bool) -> Result<Void, StorageError> {
        self.writePairingState(PairingSnapshot(
            journalName: nil, isPaired: false, pendingKeyedMark: pendingKeyedMark ? true : nil
        ))
    }

    @discardableResult
    func updateSessionAndSources(
        pairing: PairingSnapshot,
        microphonePermission: MicrophonePermissionSnapshot,
        session: SessionState,
        sourceStates: [SourceKind: SourceState],
        backlogCount: Int,
        awaitingMarkConfirmation: Bool,
        backlogKnown: Bool = true,
        backlogMinimum: Bool = false,
        hasPendingFolderFiles: Bool = false,
        canSayCaughtUp: Bool = false,
        carriedCount: Snapshot? = nil,
        returningToApp: Bool = false
    ) -> Result<Void, StorageError> {
        let outcome: (result: Result<Void, StorageError>, shouldReload: Bool) = Self.ioLock.withLock {
            let now = self.now()
            let existing = Self.freshSnapshotOrDefaultLocked(rootURLProvider: self.rootURLProvider, now: now)
            let countDue = carriedCount == nil && existing.isStoredSnapshot
                && existing.snapshot.countedAt.map { now.timeIntervalSince($0) > Self.seconds(Snapshot.maximumAge) } != false
            let contentUnchanged = existing.isStoredSnapshot
                && existing.snapshot.session == session
                && existing.snapshot.sourceStates == sourceStates
                && existing.snapshot.backlogCount == backlogCount
                && existing.snapshot.backlogKnown == backlogKnown
                && existing.snapshot.backlogMinimum == backlogMinimum
                && existing.snapshot.hasPendingFolderFiles == hasPendingFolderFiles
                && existing.snapshot.canSayCaughtUp == canSayCaughtUp
                && existing.snapshot.pairing == pairing
                && existing.snapshot.microphonePermission == microphonePermission
                && existing.snapshot.awaitingMarkConfirmation == awaitingMarkConfirmation
            if contentUnchanged, !countDue, returningToApp || Self.isWithinHeartbeatInterval(existing.snapshot, now: now) {
                return (.success(()), false)
            }

            var snapshot = existing.snapshot
            snapshot.pairing = pairing
            snapshot.microphonePermission = microphonePermission
            snapshot.session = session
            snapshot.sourceStates = sourceStates
            snapshot.countedAt = carriedCount == nil ? now : carriedCount?.countedAt
            snapshot.backlogCount = backlogCount
            snapshot.backlogKnown = backlogKnown
            snapshot.backlogMinimum = backlogMinimum
            snapshot.hasPendingFolderFiles = hasPendingFolderFiles
            snapshot.canSayCaughtUp = canSayCaughtUp
            snapshot.awaitingMarkConfirmation = awaitingMarkConfirmation
            snapshot.writtenAt = now

            switch Self.writeLocked(snapshot, rootURLProvider: self.rootURLProvider) {
            case .success:
                return (.success(()), !contentUnchanged || countDue)
            case .failure(let error):
                return (.failure(error), false)
            }
        }
        if outcome.shouldReload {
            self.reloadTimelines()
        }
        return outcome.result
    }

    /// Refreshes only `writtenAt` while a stored snapshot is fresh and live so widgets and
    /// controls do not age out past `Snapshot.maximumAge` during background recording,
    /// without burning `WidgetCenter` timeline reloads when semantic state is unchanged.
    @discardableResult
    func refreshLiveHeartbeat() -> Result<Void, StorageError> {
        Self.ioLock.withLock {
            Self.refreshLiveHeartbeatLocked(
                rootURLProvider: self.rootURLProvider,
                now: self.now,
                isCancelled: { false }
            )
        }
    }

    /// Off-main counterpart to `refreshLiveHeartbeat()`. Serializes against all `@MainActor`
    /// snapshot I/O through `ioLock` on a dedicated serial utility queue while preserving
    /// structured task cancellation, so a concurrent stop or unpair can never be overwritten.
    @discardableResult
    nonisolated func refreshLiveHeartbeatOffMain() async -> Result<Void, StorageError> {
        guard !Task.isCancelled else { return .success(()) }
        let cancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let rootURLProvider = self.rootURLProvider
        let now = self.now
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.heartbeatQueue.async {
                    let result: Result<Void, StorageError> = Self.ioLock.withLock {
                        guard !cancelled.withLock({ $0 }) else { return .success(()) }
                        return Self.refreshLiveHeartbeatLocked(
                            rootURLProvider: rootURLProvider,
                            now: now,
                            isCancelled: { cancelled.withLock { $0 } }
                        )
                    }
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

nonisolated extension AppGroupMirror.Snapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case writtenAt
        case pairing
        case microphonePermission
        case session
        case sourceStates
        case backlogCount
        case backlogKnown
        case backlogMinimum
        case countedAt
        case hasPendingFolderFiles
        case canSayCaughtUp
        case awaitingMarkConfirmation
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.writtenAt = try container.decode(Date.self, forKey: .writtenAt)
        self.pairing = try container.decode(AppGroupMirror.PairingSnapshot.self, forKey: .pairing)
        self.microphonePermission = try container.decodeIfPresent(AppGroupMirror.MicrophonePermissionSnapshot.self, forKey: .microphonePermission)
        self.session = try container.decode(AppGroupMirror.SessionState.self, forKey: .session)
        self.sourceStates = try container.decode([SourceKind: SourceState].self, forKey: .sourceStates)
        self.backlogCount = try container.decode(Int.self, forKey: .backlogCount)
        self.countedAt = try container.decodeIfPresent(Date.self, forKey: .countedAt)
        self.backlogMinimum = try container.decodeIfPresent(Bool.self, forKey: .backlogMinimum) ?? false
        self.backlogKnown = try container.decodeIfPresent(Bool.self, forKey: .backlogKnown) ?? true
        self.hasPendingFolderFiles = try container.decodeIfPresent(Bool.self, forKey: .hasPendingFolderFiles) ?? false
        self.canSayCaughtUp = try container.decodeIfPresent(Bool.self, forKey: .canSayCaughtUp) ?? false
        // For up to 60s after upgrade (`Snapshot.maximumAge`) a pre-upgrade file with no key
        // reads as not awaiting; past `maximumAge`, `snapshot()` is nil anyway. Accepted.
        self.awaitingMarkConfirmation = try container.decodeIfPresent(Bool.self, forKey: .awaitingMarkConfirmation) ?? false
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.schemaVersion, forKey: .schemaVersion)
        try container.encode(self.writtenAt, forKey: .writtenAt)
        try container.encode(self.pairing, forKey: .pairing)
        try container.encodeIfPresent(self.microphonePermission, forKey: .microphonePermission)
        try container.encode(self.session, forKey: .session)
        try container.encode(self.sourceStates, forKey: .sourceStates)
        try container.encode(self.backlogCount, forKey: .backlogCount)
        try container.encode(self.backlogKnown, forKey: .backlogKnown)
        try container.encodeIfPresent(self.countedAt, forKey: .countedAt)
        if self.backlogMinimum { try container.encode(true, forKey: .backlogMinimum) }
        try container.encode(self.hasPendingFolderFiles, forKey: .hasPendingFolderFiles)
        try container.encode(self.canSayCaughtUp, forKey: .canSayCaughtUp)
        try container.encode(self.awaitingMarkConfirmation, forKey: .awaitingMarkConfirmation)
    }
}

private extension AppGroupMirror {
    func writePairingState(_ pairing: PairingSnapshot) -> Result<Void, StorageError> {
        let outcome: (result: Result<Void, StorageError>, reload: Bool) = Self.ioLock.withLock {
            let now = self.now()
            let stored = Self.readStoredSnapshotLocked(rootURLProvider: self.rootURLProvider)
            let previous = stored?.pairing
            let changed = previous?.isPaired != pairing.isPaired
                || previous?.pendingKeyedMark != pairing.pendingKeyedMark
                || previous?.identity != pairing.identity
            let staleUnknown = pairing.isPaired && pairing.identity == nil
                && stored.map { !Self.isFresh($0, now: now) } == true
            if !changed, !staleUnknown, pairing.journalName == nil || pairing.journalName == previous?.journalName {
                return (.success(()), false)
            }
            // Pairing alone is not evidence that any source is still active.
            // A new journal must not inherit the old one's waiting count.
            var snapshot = Self.defaultSnapshot(writtenAt: now)
            if let stored, Self.isFresh(stored, now: now) {
                if !changed || !stored.pairing.isPaired {
                    snapshot = stored
                } else {
                    snapshot.writtenAt = stored.writtenAt
                    snapshot.session = stored.session
                    snapshot.sourceStates = stored.sourceStates
                    snapshot.microphonePermission = stored.microphonePermission
                }
            }
            snapshot.pairing = pairing
            if !pairing.isPaired { snapshot.awaitingMarkConfirmation = false }
            return (Self.writeLocked(snapshot, rootURLProvider: self.rootURLProvider), changed)
        }
        if outcome.reload, case .success = outcome.result { self.reloadTimelines() }
        return outcome.result
    }
}

private nonisolated extension AppGroupMirror {
    static func refreshLiveHeartbeatLocked(
        rootURLProvider: @Sendable () throws -> URL,
        now: @Sendable () -> Date,
        isCancelled: @Sendable () -> Bool
    ) -> Result<Void, StorageError> {
        guard !isCancelled() else { return .success(()) }
        let rootURL: URL
        do {
            rootURL = try rootURLProvider()
        } catch {
            appGroupMirrorLog.error("app group heartbeat failed: container unavailable")
            return .failure(.containerUnavailable)
        }
        let url = rootURL.appendingPathComponent(Snapshot.fileName)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let nsError = error as NSError
            let isMissing = (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
                || ((nsError.userInfo[NSUnderlyingErrorKey] as? NSError).map {
                    $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOENT)
                } ?? false)
            if isMissing {
                return .success(())
            }
            appGroupMirrorLog.error("app group heartbeat failed: snapshot read failed")
            return .failure(.writeFailed)
        }
        guard var snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.schemaVersion == Snapshot.currentSchemaVersion
        else {
            return .success(())
        }
        let currentNow = now()
        guard Self.isFresh(snapshot, now: currentNow),
              case .live = snapshot.session,
              !isCancelled()
        else {
            return .success(())
        }
        snapshot.writtenAt = currentNow
        return Self.writeLocked(snapshot, to: rootURL)
    }

    static func writeLocked(
        _ snapshot: Snapshot,
        rootURLProvider: @Sendable () throws -> URL
    ) -> Result<Void, StorageError> {
        let rootURL: URL
        do {
            rootURL = try rootURLProvider()
        } catch {
            appGroupMirrorLog.error("app group snapshot write failed: container unavailable")
            return .failure(.containerUnavailable)
        }
        return Self.writeLocked(snapshot, to: rootURL)
    }

    static func writeLocked(_ snapshot: Snapshot, to rootURL: URL) -> Result<Void, StorageError> {
        let data: Data
        do {
            data = try JSONEncoder().encode(snapshot)
        } catch {
            appGroupMirrorLog.error("app group snapshot write failed: encoding failed")
            return .failure(.encodingFailed)
        }

        let destinationURL = rootURL.appendingPathComponent(Snapshot.fileName)
        let temporaryURL = rootURL.appendingPathComponent(".\(Snapshot.fileName).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporaryURL)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: temporaryURL.path
            )
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            }
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: destinationURL.path
            )
            return .success(())
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            appGroupMirrorLog.error("app group snapshot write failed: file write failed")
            return .failure(.writeFailed)
        }
    }

    static func readStoredSnapshotLocked(rootURLProvider: @Sendable () throws -> URL) -> Snapshot? {
        let rootURL: URL
        do {
            rootURL = try rootURLProvider()
        } catch {
            return nil
        }
        let url = rootURL.appendingPathComponent(Snapshot.fileName)
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.schemaVersion == Snapshot.currentSchemaVersion
        else {
            return nil
        }
        return snapshot
    }

    static func freshSnapshotOrDefaultLocked(
        rootURLProvider: @Sendable () throws -> URL,
        now: Date
    ) -> (snapshot: Snapshot, isStoredSnapshot: Bool) {
        guard let snapshot = Self.readStoredSnapshotLocked(rootURLProvider: rootURLProvider),
              Self.isFresh(snapshot, now: now)
        else {
            return (Self.defaultSnapshot(writtenAt: now), false)
        }
        return (snapshot, true)
    }

    static func defaultSnapshot(writtenAt: Date) -> Snapshot {
        Snapshot(
            schemaVersion: Snapshot.currentSchemaVersion,
            writtenAt: writtenAt,
            pairing: PairingSnapshot(journalName: nil, isPaired: false),
            microphonePermission: nil,
            session: .notLive,
            sourceStates: [:],
            backlogCount: 0,
            backlogKnown: false
        )
    }

    static func isFresh(_ snapshot: Snapshot, now: Date) -> Bool {
        now <= snapshot.writtenAt.addingTimeInterval(Self.seconds(Snapshot.maximumAge))
    }

    static func isWithinHeartbeatInterval(_ snapshot: Snapshot, now: Date) -> Bool {
        now <= snapshot.writtenAt.addingTimeInterval(Self.seconds(Snapshot.activeSessionHeartbeatInterval))
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
