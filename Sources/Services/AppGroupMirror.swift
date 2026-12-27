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
    struct PairingSnapshot: Codable, Equatable, Sendable {
        let journalName: String?
        let isPaired: Bool
        // An interrupted comparison is not a pairing. Older snapshots omit this field.
        var pendingKeyedMark: Bool? = nil
    }

    enum MicrophonePermissionSnapshot: Codable, Equatable, Sendable {
        case granted
        case undetermined
        case denied
    }

    enum SessionState: Codable, Equatable, Sendable {
        case notLive
        case live(mode: ObserverMode, startedAt: Date)
    }

    struct Snapshot: Equatable, Sendable {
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
        var hasPendingFolderFiles: Bool = false
        var awaitingMarkConfirmation: Bool = false
        /// Something shared will not reach the journal. A missing key is false. The old
        /// `audioInterrupted` key is not read.
        var journalGap: Bool = false
    }

    enum StorageError: Error, Equatable, Sendable {
        case containerUnavailable
        case encodingFailed
        case writeFailed
    }

    @ObservationIgnored private let rootURLProvider: @Sendable () throws -> URL
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let reloadTimelines: @Sendable () -> Void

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
        let now = self.now()
        guard let snapshot = self.readStoredSnapshot(), self.isFresh(snapshot, now: now) else {
            return nil
        }
        return snapshot
    }

    /// Returns the stored snapshot together with its freshness verdict without discarding
    /// snapshots past `Snapshot.maximumAge`. Controls use this so an idle or closed app
    /// stays activatable while still treating any stale `.live` session as off.
    func latestStoredSnapshot() -> (snapshot: Snapshot, isFresh: Bool)? {
        guard let snapshot = self.readStoredSnapshot() else {
            return nil
        }
        return (snapshot, self.isFresh(snapshot, now: self.now()))
    }

    @discardableResult
    func writePairing(journalName: String?) -> Result<Void, StorageError> {
        self.write { snapshot, now in
            snapshot.pairing = PairingSnapshot(journalName: journalName, isPaired: true)
            snapshot.writtenAt = now
        }
    }

    @discardableResult
    func clearPairing() -> Result<Void, StorageError> {
        self.writeUnpaired(pendingKeyedMark: false)
    }

    @discardableResult
    func writeUnpaired(pendingKeyedMark: Bool) -> Result<Void, StorageError> {
        self.write { snapshot, now in
            snapshot.pairing = PairingSnapshot(
                journalName: nil, isPaired: false, pendingKeyedMark: pendingKeyedMark ? true : nil
            )
            snapshot.awaitingMarkConfirmation = false
            snapshot.writtenAt = now
        }
    }

    @discardableResult
    func updateSessionAndSources(
        pairing: PairingSnapshot,
        microphonePermission: MicrophonePermissionSnapshot,
        session: SessionState,
        sourceStates: [SourceKind: SourceState],
        backlogCount: Int,
        awaitingMarkConfirmation: Bool,
        journalGap: Bool,
        backlogKnown: Bool = true,
        hasPendingFolderFiles: Bool = false
    ) -> Result<Void, StorageError> {
        let now = self.now()
        let existing = self.freshSnapshotOrDefault(now: now)
        let contentUnchanged = existing.isStoredSnapshot
            && existing.snapshot.session == session
            && existing.snapshot.sourceStates == sourceStates
            && existing.snapshot.backlogCount == backlogCount
            && existing.snapshot.backlogKnown == backlogKnown
            && existing.snapshot.hasPendingFolderFiles == hasPendingFolderFiles
            && existing.snapshot.pairing == pairing
            && existing.snapshot.microphonePermission == microphonePermission
            && existing.snapshot.awaitingMarkConfirmation == awaitingMarkConfirmation
            && existing.snapshot.journalGap == journalGap
        if contentUnchanged, self.isWithinHeartbeatInterval(existing.snapshot, now: now) {
            return .success(())
        }

        var snapshot = existing.snapshot
        snapshot.pairing = pairing
        snapshot.microphonePermission = microphonePermission
        snapshot.session = session
        snapshot.sourceStates = sourceStates
        snapshot.backlogCount = backlogCount
        snapshot.backlogKnown = backlogKnown
        snapshot.hasPendingFolderFiles = hasPendingFolderFiles
        snapshot.awaitingMarkConfirmation = awaitingMarkConfirmation
        snapshot.journalGap = journalGap
        snapshot.writtenAt = now

        switch self.write(snapshot) {
        case .success:
            if !contentUnchanged {
                self.reloadTimelines()
            }
            return .success(())
        case .failure(let error):
            return .failure(error)
        }
    }

    /// Refreshes only `writtenAt` while a stored snapshot is fresh and live so widgets and
    /// controls do not age out past `Snapshot.maximumAge` during background recording,
    /// without burning `WidgetCenter` timeline reloads when semantic state is unchanged.
    @discardableResult
    func refreshLiveHeartbeat() -> Result<Void, StorageError> {
        let rootURL: URL
        do {
            rootURL = try self.rootURLProvider()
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
        let now = self.now()
        guard self.isFresh(snapshot, now: now),
              case .live = snapshot.session
        else {
            return .success(())
        }
        snapshot.writtenAt = now
        return self.write(snapshot)
    }
}

extension AppGroupMirror.Snapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case writtenAt
        case pairing
        case microphonePermission
        case session
        case sourceStates
        case backlogCount
        case backlogKnown
        case hasPendingFolderFiles
        case awaitingMarkConfirmation
        case journalGap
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
        self.backlogKnown = try container.decodeIfPresent(Bool.self, forKey: .backlogKnown) ?? true
        self.hasPendingFolderFiles = try container.decodeIfPresent(Bool.self, forKey: .hasPendingFolderFiles) ?? false
        // For up to 60s after upgrade (`Snapshot.maximumAge`) a pre-upgrade file with no key
        // reads as not awaiting; past `maximumAge`, `snapshot()` is nil anyway. Accepted.
        self.awaitingMarkConfirmation = try container.decodeIfPresent(Bool.self, forKey: .awaitingMarkConfirmation) ?? false
        self.journalGap = try container.decodeIfPresent(Bool.self, forKey: .journalGap) ?? false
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
        try container.encode(self.hasPendingFolderFiles, forKey: .hasPendingFolderFiles)
        try container.encode(self.awaitingMarkConfirmation, forKey: .awaitingMarkConfirmation)
        try container.encode(self.journalGap, forKey: .journalGap)
    }
}

private extension AppGroupMirror {
    func write(_ update: (inout Snapshot, Date) -> Void) -> Result<Void, StorageError> {
        let now = self.now()
        var snapshot = self.freshSnapshotOrDefault(now: now).snapshot
        update(&snapshot, now)
        return self.write(snapshot)
    }

    func write(_ snapshot: Snapshot) -> Result<Void, StorageError> {
        let rootURL: URL
        do {
            rootURL = try self.rootURLProvider()
        } catch {
            appGroupMirrorLog.error("app group snapshot write failed: container unavailable")
            return .failure(.containerUnavailable)
        }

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

    func readStoredSnapshot() -> Snapshot? {
        let rootURL: URL
        do {
            rootURL = try self.rootURLProvider()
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

    func freshSnapshotOrDefault(now: Date) -> (snapshot: Snapshot, isStoredSnapshot: Bool) {
        guard let snapshot = self.readStoredSnapshot(), self.isFresh(snapshot, now: now) else {
            return (self.defaultSnapshot(writtenAt: now), false)
        }
        return (snapshot, true)
    }

    func defaultSnapshot(writtenAt: Date) -> Snapshot {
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

    func isFresh(_ snapshot: Snapshot, now: Date) -> Bool {
        now <= snapshot.writtenAt.addingTimeInterval(Self.seconds(Snapshot.maximumAge))
    }

    func isWithinHeartbeatInterval(_ snapshot: Snapshot, now: Date) -> Bool {
        now <= snapshot.writtenAt.addingTimeInterval(Self.seconds(Snapshot.activeSessionHeartbeatInterval))
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
