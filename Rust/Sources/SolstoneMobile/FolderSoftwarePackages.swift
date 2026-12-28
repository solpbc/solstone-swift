// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import SolstoneRust

private let folderSoftwareLog = Logger(subsystem: "app.solstone.swift", category: "folders")

public enum FolderImmediateDirClass: Equatable, Sendable {
    case keep
    case silentCache
    case excludePackage
    case excludeEmptyPackage
}

public struct FolderPackageHit: Equatable, Sendable {
    public var relPath: String
    public var silent: Bool
    public var empty: Bool

    public init(relPath: String, silent: Bool, empty: Bool) {
        self.relPath = relPath
        self.silent = silent
        self.empty = empty
    }
}

public enum FolderSoftwarePackageError: Error, Equatable, Sendable {
    case detectorFailed
}

/// Bridge to the vendored Rust software-package detector plus ASCII case-insensitive
/// segment-boundary path helpers shared across iOS/iPadOS folder walks, engine, and photo sync.
public enum FolderSoftwarePackages: Sendable {
    public static let maxFFIInputBytes = 32 * 1024 * 1024

    public static func isSilentCacheDirName(_ name: String) -> Bool {
        self.asciiLower(name) == "__pycache__"
    }

    public static func classifyImmediateDir(
        dirName: String,
        childDirs: [String],
        childFiles: [String],
        siblingDirs: [String],
        siblingFiles: [String]
    ) throws -> FolderImmediateDirClass {
        var payload = Data()
        self.appendString(dirName, to: &payload)
        self.appendStringList(childDirs, to: &payload)
        self.appendStringList(childFiles, to: &payload)
        self.appendStringList(siblingDirs, to: &payload)
        self.appendStringList(siblingFiles, to: &payload)

        guard payload.count <= self.maxFFIInputBytes else {
            folderSoftwareLog.error("folder software-package classify input exceeded cap (\(payload.count, privacy: .public) bytes)")
            throw FolderSoftwarePackageError.detectorFailed
        }

        let code = self.classifyRaw(payload)
        switch code {
        case 0: return .keep
        case 1: return .silentCache
        case 2: return .excludePackage
        case 3: return .excludeEmptyPackage
        default:
            folderSoftwareLog.error("folder software-package classifier failed (code \(code, privacy: .public))")
            throw FolderSoftwarePackageError.detectorFailed
        }
    }

    public static func detectTreePackages(
        filePaths: [String],
        emptyDirs: [String]
    ) throws -> [FolderPackageHit] {
        let totalCount = filePaths.count + emptyDirs.count
        guard let countU32 = UInt32(exactly: totalCount) else {
            folderSoftwareLog.error("folder software-package entry count overflow")
            throw FolderSoftwarePackageError.detectorFailed
        }
        var payload = Data()
        payload.reserveCapacity(4 + totalCount * 32)
        self.appendUInt32LE(countU32, to: &payload)
        for path in filePaths {
            payload.append(0)
            self.appendString(path, to: &payload)
        }
        for path in emptyDirs {
            payload.append(1)
            self.appendString(path, to: &payload)
        }

        guard payload.count <= self.maxFFIInputBytes else {
            folderSoftwareLog.error("folder software-package tree input exceeded cap (\(payload.count, privacy: .public) bytes)")
            throw FolderSoftwarePackageError.detectorFailed
        }

        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let ok = payload.withUnsafeBytes { raw -> Bool in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return solstone_folder_detect_packages(ptr, payload.count, &outPtr, &outLen)
        }
        defer {
            if let outPtr {
                solstone_folder_free_bytes(outPtr, outLen)
            }
        }
        guard ok else {
            folderSoftwareLog.error("folder software-package tree detector failed")
            throw FolderSoftwarePackageError.detectorFailed
        }
        guard let outPtr, outLen >= 4 else {
            folderSoftwareLog.error("folder software-package tree detector returned truncated output")
            throw FolderSoftwarePackageError.detectorFailed
        }

        let buffer = UnsafeBufferPointer(start: outPtr, count: outLen)
        var offset = 0
        guard let hitCount = self.readUInt32LE(from: buffer, offset: &offset) else {
            folderSoftwareLog.error("folder software-package tree detector output header unreadable")
            throw FolderSoftwarePackageError.detectorFailed
        }
        var hits: [FolderPackageHit] = []
        hits.reserveCapacity(Int(hitCount))
        for _ in 0..<hitCount {
            guard offset < buffer.count else {
                folderSoftwareLog.error("folder software-package tree detector output truncated at kind")
                throw FolderSoftwarePackageError.detectorFailed
            }
            let kind = buffer[offset]
            offset += 1
            guard let path = self.readString(from: buffer, offset: &offset) else {
                folderSoftwareLog.error("folder software-package tree detector output truncated at path")
                throw FolderSoftwarePackageError.detectorFailed
            }
            switch kind {
            case 1:
                hits.append(FolderPackageHit(relPath: path, silent: true, empty: false))
            case 2:
                hits.append(FolderPackageHit(relPath: path, silent: false, empty: false))
            case 3:
                hits.append(FolderPackageHit(relPath: path, silent: false, empty: true))
            default:
                folderSoftwareLog.error("folder software-package tree detector returned unknown kind \(kind, privacy: .public)")
                throw FolderSoftwarePackageError.detectorFailed
            }
        }
        guard offset == buffer.count else {
            folderSoftwareLog.error("folder software-package tree detector returned trailing bytes")
            throw FolderSoftwarePackageError.detectorFailed
        }
        return hits
    }

    public static func classifyRaw(_ payload: Data) -> UInt8 {
        payload.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return solstone_folder_classify_dir(ptr, payload.count)
        }
    }

    public static func detectRaw(_ payload: Data) -> Bool {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen: Int = 0
        let ok = payload.withUnsafeBytes { raw in
            let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return solstone_folder_detect_packages(ptr, payload.count, &outPtr, &outLen)
        }
        if let outPtr {
            solstone_folder_free_bytes(outPtr, outLen)
        }
        return ok
    }

    // MARK: - ASCII case-insensitive segment-boundary helpers

    public static func asciiLower(_ s: String) -> String {
        var bytes = Array(s.utf8)
        for i in bytes.indices where bytes[i] >= 0x41 && bytes[i] <= 0x5A {
            bytes[i] &+= 0x20
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    @inline(__always)
    private static func asciiLowerByte(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
    }

    /// Pure UTF-8 ASCII case-insensitive segment-boundary match, matching
    /// `software_packages.rs::path_in_prefix_ci` byte-for-byte with no grapheme
    /// or NFC/NFD index mixing. Empty prefix never matches.
    public static func pathInPrefixCI(_ rel: String, prefix: String) -> Bool {
        let p = prefix.utf8
        guard !p.isEmpty else { return false }
        let r = rel.utf8
        guard r.count >= p.count else { return false }
        var ri = r.startIndex
        var pi = p.startIndex
        while pi < p.endIndex {
            if self.asciiLowerByte(r[ri]) != self.asciiLowerByte(p[pi]) { return false }
            ri = r.index(after: ri)
            pi = p.index(after: pi)
        }
        return ri == r.endIndex || r[ri] == 0x2F
    }

    public static func pathUnderPrefixesCI<S: Sequence>(_ rel: String, prefixes: S) -> Bool where S.Element == String {
        prefixes.contains { self.pathInPrefixCI(rel, prefix: $0) }
    }

    public static func prefixesOverlapCI(_ a: String, _ b: String) -> Bool {
        self.pathInPrefixCI(a, prefix: b) || self.pathInPrefixCI(b, prefix: a)
    }

    public static func mergePackagePrefixesCI(_ prefixes: [String]) -> [String] {
        let nonEmpty = prefixes.filter { !$0.isEmpty }
        let ordered = nonEmpty.sorted { lhs, rhs in
            let la = self.asciiLower(lhs)
            let lb = self.asciiLower(rhs)
            if la != lb { return la < lb }
            return lhs < rhs
        }
        var kept: [String] = []
        for candidate in ordered {
            if kept.contains(where: { self.pathInPrefixCI(candidate, prefix: $0) }) {
                continue
            }
            kept.append(candidate)
        }
        return kept.sorted()
    }

    // MARK: - Binary framing

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendString(_ s: String, to data: inout Data) {
        let utf8 = Array(s.utf8)
        self.appendUInt32LE(UInt32(utf8.count), to: &data)
        data.append(contentsOf: utf8)
    }

    private static func appendStringList(_ list: [String], to data: inout Data) {
        self.appendUInt32LE(UInt32(list.count), to: &data)
        for item in list {
            self.appendString(item, to: &data)
        }
    }

    private static func readUInt32LE(from buffer: UnsafeBufferPointer<UInt8>, offset: inout Int) -> UInt32? {
        guard offset + 4 <= buffer.count else { return nil }
        let v = UInt32(buffer[offset])
            | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16)
            | (UInt32(buffer[offset + 3]) << 24)
        offset += 4
        return v
    }

    private static func readString(from buffer: UnsafeBufferPointer<UInt8>, offset: inout Int) -> String? {
        guard let len = self.readUInt32LE(from: buffer, offset: &offset) else { return nil }
        let count = Int(len)
        guard offset + count <= buffer.count else { return nil }
        let slice = UnsafeBufferPointer(rebasing: buffer[offset..<(offset + count)])
        offset += count
        return String(validating: slice, as: UTF8.self)
    }
}
