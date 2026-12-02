// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import os

nonisolated private let heldSocialJoinLog = Logger(subsystem: "app.solstone.swift", category: "social-join")

/// A validated shared-space invite held on this device. Its space address is private
/// and must never be logged or rendered directly.
nonisolated struct HeldSocialJoin: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let spaceRef: String

    init?(spaceRef: String) {
        guard SocialJoinLink.isValidSpaceRef(spaceRef) else { return nil }
        self.spaceRef = spaceRef
    }

    var description: String {
        "HeldSocialJoin(<redacted>)"
    }

    var debugDescription: String {
        self.description
    }
}

nonisolated protocol HeldSocialJoinPersisting: Sendable {
    func load() -> HeldSocialJoin?
    @discardableResult func save(_ spaceRef: String) -> Bool
    func clear()
    @discardableResult func clearIfMatching(_ spaceRef: String) -> Bool
}

/// Durable app-private file storage for a held social join invite under `Application Support`.
/// Writes atomically with owner-only `0600` permissions and
/// `FileProtectionType.completeUntilFirstUserAuthentication`, strictly re-validating
/// the `space_ref` on both write and read.
nonisolated final class HeldSocialJoinStore: HeldSocialJoinPersisting, @unchecked Sendable {
    private struct DiskRecord: Codable {
        let version: Int
        let spaceRef: String

        enum CodingKeys: String, CodingKey {
            case version
            case spaceRef = "space_ref"
        }
    }

    private static let currentVersion = 1
    private static let maxRecordBytes = 8_192

    let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL = HeldSocialJoinStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("SocialJoin", isDirectory: true)
            .appendingPathComponent("held-join.json")
    }

    func load() -> HeldSocialJoin? {
        self.lock.withLock {
            self.loadUnlocked()
        }
    }

    @discardableResult
    func save(_ spaceRef: String) -> Bool {
        guard SocialJoinLink.isValidSpaceRef(spaceRef) else { return false }
        return self.lock.withLock {
            self.saveUnlocked(spaceRef)
        }
    }

    func clear() {
        self.lock.withLock {
            self.clearUnlocked()
        }
    }

    @discardableResult
    func clearIfMatching(_ spaceRef: String) -> Bool {
        self.lock.withLock {
            guard let current = self.loadUnlocked(), current.spaceRef == spaceRef else {
                return false
            }
            self.clearUnlocked()
            return true
        }
    }

    private func loadUnlocked() -> HeldSocialJoin? {
        let fd = self.fileURL.path.withCString { path in
            Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0,
              info.st_size <= Self.maxRecordBytes
        else {
            return nil
        }

        let expectedBytes = Int(info.st_size)
        var buffer = Data(count: expectedBytes)
        var offset = 0
        let readSucceeded = buffer.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            while offset < expectedBytes {
                let count = Darwin.read(fd, base.advanced(by: offset), expectedBytes - offset)
                if count > 0 {
                    offset += count
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return offset > 0
        }
        guard readSucceeded else { return nil }
        if offset < expectedBytes {
            buffer.removeSubrange(offset..<expectedBytes)
        }

        guard let record = try? JSONDecoder().decode(DiskRecord.self, from: buffer),
              record.version == Self.currentVersion
        else {
            return nil
        }
        return HeldSocialJoin(spaceRef: record.spaceRef)
    }

    private func saveUnlocked(_ spaceRef: String) -> Bool {
        let directory = self.fileURL.deletingLastPathComponent()
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [
                    .posixPermissions: 0o700,
                    .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
                ]
            )
            _ = directory.path.withCString { Darwin.chmod($0, mode_t(0o700)) }
            var dirURL = directory
            var dirValues = URLResourceValues()
            dirValues.isExcludedFromBackup = true
            try? dirURL.setResourceValues(dirValues)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let payload = try encoder.encode(DiskRecord(version: Self.currentVersion, spaceRef: spaceRef))

            let tempURL = directory.appendingPathComponent(".held-join-\(UUID().uuidString).tmp")
            let flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC
            let fd = tempURL.path.withCString { Darwin.open($0, flags, mode_t(0o600)) }
            guard fd >= 0 else {
                heldSocialJoinLog.error("held social join temp open failed")
                return false
            }

            var closed = false
            func cleanupTemp() {
                if !closed {
                    _ = Darwin.close(fd)
                    closed = true
                }
                _ = tempURL.path.withCString { Darwin.unlink($0) }
            }

            guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
                cleanupTemp()
                heldSocialJoinLog.error("held social join chmod failed")
                return false
            }

            let wroteAll = payload.withUnsafeBytes { rawBuffer -> Bool in
                guard let base = rawBuffer.baseAddress else { return false }
                var written = 0
                while written < rawBuffer.count {
                    let count = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if count > 0 {
                        written += count
                    } else if count < 0 && errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
            guard wroteAll else {
                cleanupTemp()
                heldSocialJoinLog.error("held social join write failed")
                return false
            }

            _ = Darwin.fsync(fd)
            guard Darwin.close(fd) == 0 else {
                closed = true
                cleanupTemp()
                heldSocialJoinLog.error("held social join close failed")
                return false
            }
            closed = true

            try? fileManager.setAttributes(
                [
                    .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
                    .posixPermissions: 0o600,
                ],
                ofItemAtPath: tempURL.path
            )
            var protectedTempURL = tempURL
            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            try? protectedTempURL.setResourceValues(fileValues)

            let renamed = tempURL.path.withCString { sourcePath in
                self.fileURL.path.withCString { destPath in
                    Darwin.rename(sourcePath, destPath) == 0
                }
            }
            guard renamed else {
                cleanupTemp()
                heldSocialJoinLog.error("held social join rename failed")
                return false
            }

            try? fileManager.setAttributes(
                [
                    .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
                    .posixPermissions: 0o600,
                ],
                ofItemAtPath: self.fileURL.path
            )
            return true
        } catch {
            heldSocialJoinLog.error("held social join save failed")
            return false
        }
    }

    private func clearUnlocked() {
        _ = self.fileURL.path.withCString { Darwin.unlink($0) }
    }
}

nonisolated final class MemoryHeldSocialJoinStore: HeldSocialJoinPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var current: HeldSocialJoin?

    init(initialSpaceRef: String? = nil) {
        if let initialSpaceRef {
            self.current = HeldSocialJoin(spaceRef: initialSpaceRef)
        }
    }

    func load() -> HeldSocialJoin? {
        self.lock.withLock { self.current }
    }

    @discardableResult
    func save(_ spaceRef: String) -> Bool {
        guard let validated = HeldSocialJoin(spaceRef: spaceRef) else { return false }
        self.lock.withLock {
            self.current = validated
        }
        return true
    }

    func clear() {
        self.lock.withLock {
            self.current = nil
        }
    }

    @discardableResult
    func clearIfMatching(_ spaceRef: String) -> Bool {
        self.lock.withLock {
            guard self.current?.spaceRef == spaceRef else { return false }
            self.current = nil
            return true
        }
    }
}
