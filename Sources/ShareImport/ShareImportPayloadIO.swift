// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation

nonisolated protocol ShareImportPayloadIO: Sendable {
    func byteCount(at url: URL) throws -> Int64
    func itemDates(at url: URL) throws -> (created: Date?, modified: Date?)
    func importantUsageCapacity(at url: URL) throws -> Int64?
    func copyItem(at sourceURL: URL, to destinationURL: URL) throws
    func readWholeFile(at url: URL) throws -> Data
}

nonisolated final class FoundationShareImportPayloadIO: ShareImportPayloadIO, @unchecked Sendable {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func byteCount(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        if let fileSize = values.fileSize {
            return Int64(fileSize)
        }
        let attributes = try self.fileManager.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else {
            throw CocoaError(.fileReadUnknown)
        }
        return size.int64Value
    }

    func itemDates(at url: URL) throws -> (created: Date?, modified: Date?) {
        let values = try url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return (values.creationDate, values.contentModificationDate)
    }

    func importantUsageCapacity(at url: URL) throws -> Int64? {
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values.volumeAvailableCapacityForImportantUsage
    }

    func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
        // Pin the source inode. A provider replacing a path during delivery cannot publish a
        // symlink into the App Group, grow beyond the file limit, or expose a partial copy.
        let fd = open(sourceURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ShareImportStoreError.unreadable }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ShareImportStoreError.unreadable }
        guard info.st_size >= 0, info.st_size <= ShareImportFileSink.maxFileBytes else { throw ShareImportStoreError.tooLarge }
        let output = open(destinationURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let destination = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        var remaining = info.st_size
        while remaining > 0 {
            let count = try autoreleasepool {
                let data = try source.read(upToCount: Int(min(remaining, 256 * 1024))) ?? Data()
                guard !data.isEmpty else { throw ShareImportStoreError.unreadable }
                try destination.write(contentsOf: data)
                return data.count
            }
            remaining -= Int64(count)
        }
        guard (try source.read(upToCount: 1) ?? Data()).isEmpty else { throw ShareImportStoreError.unreadable }
        try destination.close()
    }

    func readWholeFile(at url: URL) throws -> Data {
        try Data(contentsOf: url)
    }
}
