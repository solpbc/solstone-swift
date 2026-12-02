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
    private static let convertibleImageExtensions: Set<String> = ["heic", "heif", "tif", "tiff"]
    private static let assetLinkAllowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))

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

        var finalBody = bytes
        var finalAssets = assets
        var convertedSources: [String: URL] = [:]
        var convertTempDir: URL?
        defer {
            if let convertTempDir {
                try? FileManager.default.removeItem(at: convertTempDir)
            }
        }

        let hasConvertibleImage = assets.contains { entry in
            let ext = (entry.path as NSString).pathExtension.lowercased()
            return convertibleImageExtensions.contains(ext)
        }
        if hasConvertibleImage {
            let tempDir = destination.deletingLastPathComponent()
                .appendingPathComponent("note-convert-\(UUID().uuidString)", isDirectory: true)
            if (try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)) != nil {
                convertTempDir = tempDir
                var usedLowerNames = Set(assets.map { String($0.path.dropFirst("Attachments/".count)).lowercased() })
                var renames: [String: String] = [:]
                var candidateAssets: [Entry] = []
                var candidateConverted: [String: URL] = [:]

                for (idx, entry) in assets.enumerated() {
                    let oldName = String(entry.path.dropFirst("Attachments/".count))
                    let ext = (oldName as NSString).pathExtension.lowercased()
                    guard convertibleImageExtensions.contains(ext) else {
                        candidateAssets.append(entry)
                        continue
                    }
                    let converted: (newPath: String, jpegURL: URL, jpegSize: Int)? = autoreleasepool {
                        let rawURL = tempDir.appendingPathComponent("raw-\(idx)")
                        let jpegURL = tempDir.appendingPathComponent("out-\(idx).jpg")
                        defer { try? FileManager.default.removeItem(at: rawURL) }
                        do {
                            let file = try openEntry(oldName, at: attachments.fileDescriptor)
                            guard try size(file) == entry.size else { return nil }
                            try Data().write(to: rawURL)
                            let rawOut = try FileHandle(forWritingTo: rawURL)
                            defer { try? rawOut.close() }
                            try copy(file, size: entry.size, to: rawOut)
                            try ShareImportImageTranscode.transcodeToJPEG(
                                from: rawURL,
                                to: jpegURL,
                                quality: 0.90,
                                rejectMultiFrameTIFF: true
                            )
                            let jpegHandle = try openEntry(jpegURL.path, at: AT_FDCWD)
                            let jpegSize = try size(jpegHandle)
                            guard jpegSize > 0, jpegSize <= maxPackageBytes else {
                                try? FileManager.default.removeItem(at: jpegURL)
                                return nil
                            }
                            guard let newName = allocateConvertedFilename(from: oldName, usedLowerNames: &usedLowerNames) else {
                                try? FileManager.default.removeItem(at: jpegURL)
                                return nil
                            }
                            return ("Attachments/" + newName, jpegURL, jpegSize)
                        } catch {
                            try? FileManager.default.removeItem(at: jpegURL)
                            return nil
                        }
                    }
                    if let converted {
                        renames[entry.path] = converted.newPath
                        candidateConverted[converted.newPath] = converted.jpegURL
                        candidateAssets.append(Entry(path: converted.newPath, size: converted.jpegSize))
                    } else {
                        candidateAssets.append(entry)
                    }
                }

                if !renames.isEmpty,
                   let originalMarkdown = String(data: bytes, encoding: .utf8)
                {
                    let rewrittenMarkdown = rewriteAssetLinks(in: originalMarkdown, renames: renames)
                    let rewrittenData = Data(rewrittenMarkdown.utf8)
                    let sortedCandidates = candidateAssets.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
                    if rewrittenData.count <= maxBodyBytes,
                       (try? validateReferences(in: rewrittenData, assets: Set(sortedCandidates.map(\.path)))) != nil
                    {
                        finalBody = rewrittenData
                        finalAssets = sortedCandidates
                        convertedSources = candidateConverted
                    }
                }
            }
        }

        let files = [Entry(path: body, size: finalBody.count)] + finalAssets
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
        try out.write(contentsOf: finalBody)
        for entry in finalAssets {
            if let convertedURL = convertedSources[entry.path] {
                let file = try openEntry(convertedURL.path, at: AT_FDCWD)
                guard try size(file) == entry.size else { throw ShareNoteIntakeError.incomplete }
                try copy(file, size: entry.size, to: out)
            } else {
                let name = String(entry.path.dropFirst("Attachments/".count))
                let file = try openEntry(name, at: attachments.fileDescriptor)
                guard try size(file) == entry.size else { throw ShareNoteIntakeError.incomplete }
                try copy(file, size: entry.size, to: out)
            }
        }
        return ((body as NSString).deletingPathExtension + ".solnote", Int64(length))
    }

    private static func allocateConvertedFilename(from originalName: String, usedLowerNames: inout Set<String>) -> String? {
        let rawStem = (originalName as NSString).deletingPathExtension
        let stem = rawStem.isEmpty ? "image" : rawStem
        var attempt = 1
        while attempt <= maxFiles + 16 {
            let candidate = attempt == 1 ? "\(stem).jpg" : "\(stem)-\(attempt).jpg"
            let lower = candidate.lowercased()
            if !usedLowerNames.contains(lower),
               validName(candidate),
               ("Attachments/" + candidate).utf8.count <= 1024
            {
                usedLowerNames.insert(lower)
                return candidate
            }
            attempt += 1
        }
        return nil
    }

    private static func percentEncodeAssetPath(_ path: String) -> String {
        guard path.hasPrefix("Attachments/") else { return path }
        let name = String(path.dropFirst("Attachments/".count))
        let encoded = name.addingPercentEncoding(withAllowedCharacters: assetLinkAllowedCharacters) ?? name
        return "Attachments/" + encoded
    }

    /// Rewrites Markdown link destinations (`](dest)` and `](<dest>)`) whose percent-decoded path
    /// matches a renamed attachment, leaving code spans, fenced blocks, alt text, and prose untouched.
    static func rewriteAssetLinks(in markdown: String, renames: [String: String]) -> String {
        guard !renames.isEmpty else { return markdown }
        let chars = Array(markdown)
        let n = chars.count
        var out = String()
        out.reserveCapacity(markdown.count)
        var i = 0
        var activeFenceBackticks = 0
        var activeInlineBackticks = 0

        while i < n {
            let ch = chars[i]

            // Track fenced code blocks (``` at start of line) and inline code spans (`...`).
            if ch == "`" {
                let start = i
                while i < n && chars[i] == "`" { i += 1 }
                let runLen = i - start
                let isLineStart = start == 0 || chars[start - 1] == "\n"
                if activeInlineBackticks == 0 && runLen >= 3 && isLineStart {
                    if activeFenceBackticks == 0 {
                        activeFenceBackticks = runLen
                    } else if runLen >= activeFenceBackticks {
                        activeFenceBackticks = 0
                    }
                } else if activeFenceBackticks == 0 {
                    if activeInlineBackticks == 0 {
                        activeInlineBackticks = runLen
                    } else if runLen == activeInlineBackticks {
                        activeInlineBackticks = 0
                    }
                }
                out.append(contentsOf: chars[start..<i])
                continue
            }

            if activeFenceBackticks == 0 && activeInlineBackticks == 0,
               ch == "]", i + 1 < n, chars[i + 1] == "("
            {
                out.append("](")
                i += 2
                // Copy optional leading horizontal whitespace.
                while i < n && (chars[i] == " " || chars[i] == "\t") {
                    out.append(chars[i])
                    i += 1
                }
                if i < n && chars[i] == "<" {
                    // Angle-bracketed destination: `](<...>)`
                    let openIdx = i
                    var j = i + 1
                    while j < n && chars[j] != ">" && chars[j] != "\n" {
                        if chars[j] == "\\" && j + 1 < n { j += 2 } else { j += 1 }
                    }
                    if j < n && chars[j] == ">" {
                        let rawDest = String(chars[(openIdx + 1)..<j])
                        if let decoded = rawDest.removingPercentEncoding,
                           let replacement = renames[decoded]
                        {
                            out.append("<")
                            out.append(percentEncodeAssetPath(replacement))
                            out.append(">")
                            i = j + 1
                            continue
                        }
                    }
                    out.append(chars[openIdx])
                    i = openIdx + 1
                    continue
                } else {
                    // Unbracketed destination up to whitespace, newline, or balanced `)`.
                    let destStart = i
                    var j = i
                    var parenDepth = 0
                    while j < n {
                        let c = chars[j]
                        if c == " " || c == "\t" || c == "\n" || c == "\r" { break }
                        if c == "(" {
                            parenDepth += 1
                        } else if c == ")" {
                            if parenDepth == 0 { break }
                            parenDepth -= 1
                        } else if c == "\\" && j + 1 < n {
                            j += 2
                            continue
                        }
                        j += 1
                    }
                    if j > destStart {
                        let rawDest = String(chars[destStart..<j])
                        if let decoded = rawDest.removingPercentEncoding,
                           let replacement = renames[decoded]
                        {
                            out.append(percentEncodeAssetPath(replacement))
                            i = j
                            continue
                        }
                        out.append(contentsOf: chars[destStart..<j])
                        i = j
                        continue
                    }
                }
                continue
            }

            out.append(ch)
            i += 1
        }
        return out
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
