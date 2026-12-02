// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation

nonisolated enum ShareNoteIntakeError: Error {
    case folder
    case incomplete
}

nonisolated enum ShareNotePackage {
    static let maxBodyBytes = 4 * 1024 * 1024
    static let maxPackageBytes = 128 * 1024 * 1024
    static let maxFiles = 256
    private static let maxManifestBytes = 1024 * 1024

    private struct Entry: Encodable {
        let path: String
        let size: Int
    }

    private struct Manifest: Encodable {
        let body: String
        let files: [Entry]
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 1024 &&
            name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:%?#").union(.controlCharacters)) == nil
    }

    private static func openEntry(_ name: String, at parent: Int32, directory: Bool = false) throws -> FileHandle {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { throw ShareNoteIntakeError.incomplete }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG)
        else { throw ShareNoteIntakeError.incomplete }
        return file
    }

    // Read one directory level at a time and stop as soon as this exceeds a document's limits.
    private static func names(in directory: FileHandle, limit: Int) throws -> [String] {
        let fd = dup(directory.fileDescriptor)
        guard fd >= 0 else { throw ShareNoteIntakeError.incomplete }
        guard let dir = fdopendir(fd) else {
            close(fd)
            throw ShareNoteIntakeError.incomplete
        }
        defer { closedir(dir) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw ShareNoteIntakeError.incomplete }
                return names
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let name else { throw ShareNoteIntakeError.folder }
            if name == "." || name == ".." { continue }
            guard names.count < limit, validName(name) else { throw ShareNoteIntakeError.folder }
            names.append(name)
        }
    }

    private static func size(_ file: FileHandle) throws -> Int {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let size = Int(exactly: info.st_size), size >= 0 else { throw ShareNoteIntakeError.incomplete }
        return size
    }

    static func readBody(at url: URL) throws -> Data {
        guard url.isLocalShareFile else { throw ShareNoteIntakeError.incomplete }
        let file = try openEntry(url.path, at: AT_FDCWD)
        return try boundedBody(file)
    }

    private static func boundedBody(_ file: FileHandle) throws -> Data {
        let count = try size(file)
        guard count <= maxBodyBytes else { throw ShareImportStoreError.tooLarge }
        let bytes = try file.read(upToCount: maxBodyBytes + 1) ?? Data()
        guard bytes.count == count else { throw ShareNoteIntakeError.incomplete }
        return bytes
    }

    /// Inspect an exported document and materialize exactly one file in a private queue staging directory.
    static func land(folder: URL, at destination: URL, reserve: (Int64) throws -> Void) throws -> (String, Int64) {
        let root = try openEntry(folder.path, at: AT_FDCWD, directory: true)
        let rootNames = try names(in: root, limit: 2)
        let bodies = rootNames.filter { ($0 as NSString).pathExtension.lowercased() == "md" }
        guard bodies.count == 1, let body = bodies.first,
              rootNames.allSatisfy({ $0 == body || $0 == "Attachments" }) else { throw ShareNoteIntakeError.folder }

        let document = try openEntry(body, at: root.fileDescriptor)
        let bytes = try boundedBody(document)
        guard !bytes.isEmpty, String(data: bytes, encoding: .utf8) != nil else { throw ShareNoteIntakeError.incomplete }
        var assets: [Entry] = []
        let attachments = rootNames.contains("Attachments") ? try openEntry("Attachments", at: root.fileDescriptor, directory: true) : nil
        if let directory = attachments {
            let names = try names(in: directory, limit: maxFiles - 1)
            var seen = Set<String>()
            for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                let path = "Attachments/" + name
                guard path.utf8.count <= 1024, seen.insert(path.lowercased()).inserted else { throw ShareNoteIntakeError.incomplete }
                let file = try openEntry(name, at: directory.fileDescriptor)
                let count = try size(file)
                guard count > 0, count <= maxPackageBytes else { throw ShareNoteIntakeError.incomplete }
                assets.append(Entry(path: path, size: count))
            }
        }

        let expected = Set(assets.map(\.path))
        try validateReferences(in: bytes, assets: expected)
        guard let attachments, !assets.isEmpty else {
            try reserve(Int64(bytes.count))
            try bytes.write(to: destination)
            return (body, Int64(bytes.count))
        }

        let files = [Entry(path: body, size: bytes.count)] + assets
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifest = try encoder.encode(Manifest(body: body, files: files))
        let length = files.reduce(12 + manifest.count) { $0 + $1.size }
        guard manifest.count <= maxManifestBytes, length <= maxPackageBytes else { throw ShareImportStoreError.tooLarge }
        try reserve(Int64(length))
        var header = Data("SOLNOTE1".utf8)
        withUnsafeBytes(of: UInt32(manifest.count).bigEndian) { header.append(contentsOf: $0) }
        header.append(manifest)
        try header.write(to: destination)
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        try out.seekToEnd()
        try out.write(contentsOf: bytes)
        for entry in assets {
            let name = String(entry.path.dropFirst("Attachments/".count))
            let file = try openEntry(name, at: attachments.fileDescriptor)
            guard try size(file) == entry.size else { throw ShareNoteIntakeError.incomplete }
            try copy(file, size: entry.size, to: out)
        }
        return ((body as NSString).deletingPathExtension + ".solnote", Int64(length))
    }

    static func stageAsset(from source: URL, to destination: URL) throws -> Int {
        guard source.isLocalShareFile else { throw ShareNoteIntakeError.incomplete }
        let file = try openEntry(source.path, at: AT_FDCWD)
        let bytes = try size(file)
        guard bytes > 0, bytes <= maxPackageBytes else { throw ShareImportStoreError.tooLarge }
        let capacity = try destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = capacity.volumeAvailableCapacityForImportantUsage, available >= bytes else { throw ShareImportStoreError.noRoom }
        try Data().write(to: destination)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try copy(file, size: bytes, to: output)
        return bytes
    }

    private static func copy(_ source: FileHandle, size: Int, to output: FileHandle) throws {
        var remaining = size
        while remaining > 0 {
            let count = try autoreleasepool {
                let chunk = try source.read(upToCount: min(256 * 1024, remaining)) ?? Data()
                guard !chunk.isEmpty else { throw ShareNoteIntakeError.incomplete }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            remaining -= count
        }
        guard (try source.read(upToCount: 1) ?? Data()).isEmpty else { throw ShareNoteIntakeError.incomplete }
    }

    private static func validateReferences(in bytes: Data, assets: Set<String>) throws {
        guard let markdown = String(data: bytes, encoding: .utf8) else { throw ShareNoteIntakeError.incomplete }
        // A raw HTML element can introduce a resource that Markdown runs do not expose.
        if !assets.isEmpty, markdown.range(of: #"<(?:[!?]|/?[A-Za-z][A-Za-z0-9-]*(?:\s|/?>))"#, options: .regularExpression) != nil {
            throw ShareNoteIntakeError.incomplete
        }
        if assets.isEmpty, !markdown.contains("["), !markdown.contains("<") { return }
        let attributed = try AttributedString(markdown: bytes)
        let expected = Set(assets.map { Data($0.utf8) })
        var seen = Set<Data>()
        var references = 0
        for run in attributed.runs {
            for case let target? in [run.imageURL, run.link] {
                let reference = target.relativeString
                if reference.hasPrefix("#") || ["https://", "http://", "mailto:"].contains(where: { reference.hasPrefix($0) }) {
                    guard run.imageURL == nil else { throw ShareNoteIntakeError.incomplete }
                    continue
                }
                references += 1
                guard references <= 8192, run.link == nil || run.imageURL == nil else { throw ShareNoteIntakeError.incomplete }
                guard target.scheme == nil, let path = target.relativeString.removingPercentEncoding,
                      expected.contains(Data(path.utf8)) else { throw ShareNoteIntakeError.incomplete }
                seen.insert(Data(path.utf8))
            }
        }
        guard seen == expected else { throw ShareNoteIntakeError.incomplete }
    }
}


nonisolated struct ShareNoteAssetSink: ShareFileSink {
    let destination: URL
    func consume(sourceURL: URL, isInPlace: Bool) throws -> ShareFileDelivery {
        let size = try ShareNotePackage.stageAsset(from: sourceURL, to: destination)
        return ShareFileDelivery(byteCount: Int64(size), itemTime: Date(), basis: "file",
                                 contentType: "public.data", filename: destination.lastPathComponent)
    }
}
