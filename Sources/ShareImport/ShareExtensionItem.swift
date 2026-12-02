// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import UIKit
import UniformTypeIdentifiers

/// Previews belong to one extension item. No selection-wide text or filename heuristics.
@MainActor
final class ShareExtensionItem {
    typealias Outcome = (name: String?, result: ShareImportResult)

    let title: String?
    let body: NSAttributedString?
    let providers: [ShareExtensionItemProvider]
    private var embedded = [Data: Int]()
    private var preview: (ObjectIdentifier, Result<String, Error>)?

    func loadText(for source: any ShareItemProvider, representation: any ShareItemProvider) async throws -> String {
        if let preview, preview.0 == ObjectIdentifier(source) { return try preview.1.get() }
        return try await representation.loadText()
    }

    init(_ item: NSExtensionItem) {
        self.title = item.attributedTitle?.string
        self.body = item.attributedContentText
        self.providers = (item.attachments ?? []).map { ShareExtensionItemProvider(provider: $0) }
    }

    var text: String {
        let body = body?.string ?? ""
        guard let title, !title.isEmpty else { return body }
        if body.isEmpty { return title }
        if body.components(separatedBy: .newlines).first == title { return body }
        return title + "\n\n" + body
    }

    /// The direct note shape supplies a named drawing, a body, and a second copy of the body.
    /// Verify both relationships inside this one item before treating a separate provider as an asset.
    func directDrawing(from activeProviders: [ShareExtensionItemProvider]? = nil) async throws -> (provider: ShareExtensionItemProvider, name: String, noteTitle: String, markdown: String)? {
        let candidates = activeProviders ?? providers
        guard let body = body?.string, !body.isEmpty,
              let firstLine = body.components(separatedBy: .newlines).first,
              !firstLine.isEmpty else { return nil }
        let previews = candidates.filter { provider in
            guard let type = provider.registeredContentType() else { return false }
            return provider.suggestedFilename() == nil && ShareImportCoordinator.isSnippetType(type)
        }
        guard previews.count == 1, let textProvider = previews.first else { return nil }
        // Only a matching object marker establishes a relationship. A failed load from a
        // separate text selection leaves that selection and every other provider independent.
        let preview: String
        do {
            preview = try await textProvider.loadText()
            self.preview = (ObjectIdentifier(textProvider), .success(preview))
        } catch {
            self.preview = (ObjectIdentifier(textProvider), .failure(error))
            return nil
        }
        let parts = preview.components(separatedBy: "\u{FFFC}")
        guard parts.count > 1, parts.joined() == body else { return nil }
        guard parts.count == 2, candidates.count == 2,
              let image = candidates.first(where: { $0 !== textProvider }),
              let type = image.registeredContentType(), ShareImportCoordinator.isSupportedImageContentType(type),
              let name = image.suggestedFilename(), ShareNotePackage.validName(name),
              (name as NSString).deletingPathExtension == firstLine else { throw ShareNoteIntakeError.incomplete }
        let markdown = parts[0] + Self.attachmentLink(name: name, inlineImage: true) + parts[1]
        return (image, name, firstLine, markdown)
    }

    static func attachmentLink(name: String, inlineImage: Bool) -> String {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
        let label = name.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        return (inlineImage ? "!" : "") + "[\(label)](Attachments/\(encoded))"
    }

    var hasEmbeddedAttachment: Bool {
        guard let body else { return false }
        var found = false
        body.enumerateAttribute(.attachment, in: NSRange(location: 0, length: body.length)) { value, _, stop in
            if value != nil { found = true; stop.pointee = true }
        }
        return found
    }

    func matchesText(_ text: String) -> Bool {
        if text.contains("\u{FFFC}"), text.replacingOccurrences(of: "\u{FFFC}", with: "") == body?.string { return true }
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return false }
        return [self.text, body?.string].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.contains(candidate)
    }

    func takeMatchingAttachment(at url: URL, bytes: Int64) throws -> Bool {
        guard !embedded.isEmpty, bytes <= ShareNotePackage.maxPackageBytes else { return false }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            let finished = try autoreleasepool {
                guard let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty else { return true }
                hash.update(data: chunk)
                return false
            }
            if finished { break }
        }
        let digest = Data(hash.finalize())
        guard let remaining = embedded[digest], remaining > 0 else { return false }
        if remaining == 1 { embedded.removeValue(forKey: digest) } else { embedded[digest] = remaining - 1 }
        return true
    }

    /// Only NSTextAttachment runs establish a position in the text. Save their supplied bytes at
    /// those positions, leaving unrelated NSItemProviders independent.
    func writeEmbeddedNote(in root: URL) throws {
        guard let body, body.length <= ShareNotePackage.maxBodyBytes else { throw ShareImportStoreError.tooLarge }
        let assets = root.appendingPathComponent("Attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        let string = body.string as NSString
        var markdown = ""
        var cursor = 0
        var total = 0
        var names = Set<String>()
        var failure: Error?
        body.enumerateAttribute(.attachment, in: NSRange(location: 0, length: body.length)) { value, range, stop in
            guard let value else { return }
            do {
                guard let attachment = value as? NSTextAttachment,
                      let data = attachment.contents ?? (attachment.fileWrapper?.isRegularFile == true ? attachment.fileWrapper?.regularFileContents : nil),
                      !data.isEmpty else { throw ShareNoteIntakeError.incomplete }
                let wrapper = attachment.fileWrapper
                let suggested = wrapper?.preferredFilename ?? wrapper?.filename
                let ext = attachment.fileType.flatMap { UTType($0)?.preferredFilenameExtension } ?? "bin"
                let name = suggested ?? "attachment-\(names.count + 1).\(ext)"
                guard ShareNotePackage.validName(name), names.insert(name.lowercased()).inserted,
                      names.count < ShareNotePackage.maxFiles,
                      data.count <= ShareNotePackage.maxPackageBytes - total else { throw ShareNoteIntakeError.incomplete }
                total += data.count
                try data.write(to: assets.appendingPathComponent(name))
                embedded[Data(SHA256.hash(data: data)), default: 0] += 1
                markdown += string.substring(with: NSRange(location: cursor, length: range.location - cursor))
                let isImage = UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) == true
                markdown += Self.attachmentLink(name: name, inlineImage: isImage)
                cursor = NSMaxRange(range)
            } catch {
                failure = error
                stop.pointee = true
            }
        }
        if let failure { throw failure }
        markdown += string.substring(from: cursor)
        if let title, !title.isEmpty, markdown.components(separatedBy: .newlines).first != title {
            markdown = title + "\n\n" + markdown
        }
        let name = title.flatMap { ShareNotePackage.validName($0) && $0.utf8.count < 240 ? $0 : nil } ?? "Note"
        guard markdown.utf8.count <= ShareNotePackage.maxBodyBytes else { throw ShareImportStoreError.tooLarge }
        try Data(markdown.utf8).write(to: root.appendingPathComponent(name + ".md"))
    }
}
