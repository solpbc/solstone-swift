// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation
import UIKit
import UniformTypeIdentifiers

nonisolated struct SharedWebPage: Equatable, Sendable {
    let url: String
    let title: String
    let selection: String
    let text: String
    let truncated: Bool

    var hasContent: Bool {
        if self.truncated { return true }
        if ShareImportCoordinator.normalizedWebURLString(self.url) != nil { return true }
        return [self.title, self.selection, self.text].contains {
            !ShareImportCoordinator.stripNUL($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

@MainActor
final class ShareExtensionItemProvider: ShareItemProvider {
    private let provider: NSItemProvider
    private let identifier: String?
    private let timeout: TimeInterval

    init(provider: NSItemProvider, timeout: TimeInterval = 12) {
        self.provider = provider
        self.identifier = ShareImportCoordinator.supportedContentType(
            from: provider.registeredTypeIdentifiers,
            suggestedName: provider.suggestedName
        )
        self.timeout = timeout
    }

    private init(provider: NSItemProvider, identifier: String, timeout: TimeInterval) {
        self.provider = provider
        self.identifier = identifier
        self.timeout = timeout
    }

    var isAuxiliaryMetadata: Bool {
        let ids = provider.registeredTypeIdentifiers
        guard ShareImportCoordinator.orderedTypes(ids, suggestedName: provider.suggestedName).isEmpty else {
            return false
        }
        if ids.contains(where: ShareImportCoordinator.isInvitation) { return true }
        let offersOpaquePackage = ids.contains {
            $0 == "com.apple.flat-rtfd" || UTType($0)?.conforms(to: .package) == true
        }
        if offersOpaquePackage { return false }
        let hasFileURL = ids.contains(UTType.fileURL.identifier)
        if !hasFileURL, ids.contains(where: { UTType($0)?.conforms(to: .url) == true }) { return true }
        if !hasFileURL, ids.contains(where: ShareImportCoordinator.isInternalObject) { return true }
        if !hasFileURL, provider.suggestedName == nil, ids.contains(where: ShareImportCoordinator.isPropertyList) {
            return true
        }
        return false
    }

    var hasWebPagePropertyList: Bool {
        guard self.isAuxiliaryMetadata else { return false }
        let ids = self.provider.registeredTypeIdentifiers
        guard self.provider.suggestedName == nil,
              !ids.contains(UTType.fileURL.identifier),
              !ids.contains(where: ShareImportCoordinator.isInvitation),
              !ids.contains(where: ShareImportCoordinator.isInternalObject)
        else { return false }
        return ids.contains(where: ShareImportCoordinator.isPropertyList)
    }

    var hasRemoteURL: Bool {
        guard self.isAuxiliaryMetadata else { return false }
        let ids = self.provider.registeredTypeIdentifiers
        guard !ids.contains(UTType.fileURL.identifier),
              !ids.contains(where: ShareImportCoordinator.isInvitation)
        else { return false }
        return ids.contains(where: { UTType($0)?.conforms(to: .url) == true })
    }

    func loadWebPage() async throws -> SharedWebPage? {
        guard self.hasWebPagePropertyList,
              let typeIdentifier = self.provider.registeredTypeIdentifiers.first(where: ShareImportCoordinator.isPropertyList)
        else { return nil }
        do {
            return try await self.load { request in
                self.provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { @Sendable item, error in
                    request.receive {
                        if let error { throw error }
                        return Self.parseWebPage(from: item)
                    }
                }
                return nil
            }
        } catch is CancellationError where Task.isCancelled {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    func loadRemoteURL() async throws -> String {
        guard self.hasRemoteURL,
              let typeIdentifier = self.provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .url) == true })
        else { throw ShareExtensionItemProviderError.unsupported }
        return try await self.load { request in
            self.provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { @Sendable item, error in
                request.receive {
                    if let error { throw error }
                    return try Self.decodeRemoteURL(from: item)
                }
            }
            return nil
        }
    }

    func representations() -> [any ShareItemProvider] {
        ShareImportCoordinator.orderedTypes(
            self.provider.registeredTypeIdentifiers,
            suggestedName: self.provider.suggestedName
        ).map {
            ShareExtensionItemProvider(provider: self.provider, identifier: $0, timeout: self.timeout)
        }
    }

    func registeredContentType() -> String? { self.identifier }
    func suggestedFilename() -> String? { self.provider.suggestedName }

    func deliverFile(to sink: any ShareFileSink) async throws -> ShareFileDelivery {
        guard let identifier else { throw ShareExtensionItemProviderError.unsupported }
        if identifier == UTType.fileURL.identifier {
            return try await self.load { request in
                self.provider.loadItem(forTypeIdentifier: identifier, options: nil) { item, error in
                    request.receive {
                        if let error { throw error }
                        // A file representation of public.file-url can be a file *containing* the locator.
                        let url: URL?
                        if let locator = item as? Data, locator.count <= 16 * 1024 {
                            url = URL(dataRepresentation: locator, relativeTo: nil)
                        } else if let string = item as? NSString, string.length <= 16 * 1024 {
                            url = URL(string: string as String)
                        } else {
                            url = item as? URL
                        }
                        guard let url else { throw ShareExtensionItemProviderError.missingFile }
                        return try Self.read(url: url, inPlace: true, identifier: identifier, sink: sink)
                    }
                }
                return nil
            }
        }
        let isImage = ShareImportCoordinator.isImageContentType(identifier)
        do {
            return try await self.loadFileRepresentations(identifier: identifier, isImage: isImage, sink: sink)
        } catch is KeyedImageArchiveError where isImage {
            if self.provider.canLoadObject(ofClass: UIImage.self) {
                do {
                    return try await self.loadTypedImage(identifier: identifier, sink: sink)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as ShareImportStoreError {
                    throw error
                } catch ShareExtensionItemProviderError.unsupported {
                    throw ShareExtensionItemProviderError.unsupported
                } catch let error as ShareNoteIntakeError {
                    throw error
                } catch {
                    throw ShareImportStoreError.undecodable
                }
            }
            throw ShareImportStoreError.undecodable
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ShareImportStoreError {
            throw error
        } catch ShareExtensionItemProviderError.unsupported {
            throw ShareExtensionItemProviderError.unsupported
        } catch let error as ShareNoteIntakeError {
            throw error
        } catch {
            if isImage, self.provider.canLoadObject(ofClass: UIImage.self) {
                return try await self.loadTypedImage(identifier: identifier, sink: sink)
            }
            throw error
        }
    }

    private func loadFileRepresentations(identifier: String, isImage: Bool, sink: any ShareFileSink) async throws -> ShareFileDelivery {
        do {
            return try await self.load { request in
                self.provider.loadInPlaceFileRepresentation(forTypeIdentifier: identifier) { @Sendable url, inPlace, error in
                    request.receive {
                        if let error { throw error }
                        return try Self.read(url: url, inPlace: inPlace, identifier: identifier, sink: sink)
                    }
                }
            }
        } catch is CancellationError where Task.isCancelled {
            throw CancellationError()
        } catch let error as ShareImportStoreError where error == .noRoom || error == .tooLarge || (isImage && error == .undecodable) {
            throw error
        } catch ShareExtensionItemProviderError.unsupported {
            throw ShareExtensionItemProviderError.unsupported
        } catch let error as ShareNoteIntakeError {
            throw error
        } catch let error as KeyedImageArchiveError {
            throw error
        } catch {
            return try await self.load { request in
                self.provider.loadFileRepresentation(forTypeIdentifier: identifier) { @Sendable url, error in
                    request.receive {
                        if let error { throw error }
                        return try Self.read(url: url, inPlace: false, identifier: identifier, sink: sink)
                    }
                }
            }
        }
    }

    private func loadTypedImage(identifier: String, sink: any ShareFileSink) async throws -> ShareFileDelivery {
        try await self.load { request in
            self.provider.loadObject(ofClass: UIImage.self) { @Sendable object, error in
                request.receive {
                    if let error { throw error }
                    guard let image = object as? UIImage else {
                        throw KeyedImageArchiveError.decodeFailed
                    }
                    return try Self.deliverImage(image, identifier: identifier, sink: sink)
                }
            }
        }
    }

    nonisolated private static let maxKeyedImageArchiveBytes: Int64 = 32 * 1024 * 1024

    nonisolated private static func read(
        url: URL?,
        inPlace: Bool,
        identifier: String,
        sink: any ShareFileSink
    ) throws -> ShareFileDelivery {
        guard let url, url.isLocalShareFile else { throw ShareExtensionItemProviderError.missingFile }
        let isImage = ShareImportCoordinator.isImageContentType(identifier)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard inPlace else {
            return try Self.consumeReadable(url: url, isInPlace: false, identifier: identifier, isImage: isImage, sink: sink)
        }
        var error: NSError?
        var result: Result<ShareFileDelivery, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { readable in
            result = Result {
                try Self.consumeReadable(url: readable, isInPlace: true, identifier: identifier, isImage: isImage, sink: sink)
            }
        }
        if let error { throw error }
        guard let result else { throw ShareExtensionItemProviderError.missingFile }
        return try result.get()
    }

    nonisolated private static func consumeReadable(
        url: URL,
        isInPlace: Bool,
        identifier: String,
        isImage: Bool,
        sink: any ShareFileSink
    ) throws -> ShareFileDelivery {
        if isImage, let archivedData = try Self.readKeyedImageArchiveIfPresent(at: url) {
            let image: UIImage
            do {
                guard let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: UIImage.self, from: archivedData) else {
                    throw KeyedImageArchiveError.decodeFailed
                }
                image = decoded
            } catch {
                throw KeyedImageArchiveError.decodeFailed
            }
            return try Self.deliverImage(image, identifier: identifier, sink: sink)
        }
        return try sink.consume(sourceURL: url, isInPlace: isInPlace)
    }

    nonisolated private static func readKeyedImageArchiveIfPresent(at url: URL) throws -> Data? {
        // Pin the source inode so a path swap to a symlink cannot be read and a FIFO cannot block.
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        guard let header = try? handle.read(upToCount: 8), header.starts(with: "bplist00".utf8) else {
            return nil
        }
        guard info.st_size >= 0, info.st_size <= Self.maxKeyedImageArchiveBytes else {
            throw ShareImportStoreError.tooLarge
        }
        try handle.seek(toOffset: 0)
        let maxCount = Int(Self.maxKeyedImageArchiveBytes)
        guard let data = try handle.read(upToCount: maxCount + 1) else {
            throw KeyedImageArchiveError.decodeFailed
        }
        guard data.count <= maxCount else {
            throw ShareImportStoreError.tooLarge
        }
        return data
    }

    nonisolated private static func deliverImage(
        _ image: UIImage,
        identifier: String,
        sink: any ShareFileSink
    ) throws -> ShareFileDelivery {
        let pngData = try Self.renderPNGData(from: image)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("share-image-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let tempPNG = tempDir.appendingPathComponent("image.png", isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try pngData.write(to: tempPNG, options: .atomic)
        } catch {
            if ShareImportNoRoom.matches(error) { throw ShareImportStoreError.noRoom }
            throw error
        }
        var delivery = try sink.consume(sourceURL: tempPNG, isInPlace: false)
        if !ShareImportCoordinator.needsJPEG(identifier) {
            delivery.contentType = UTType.png.identifier
            delivery.filename = Self.pngFilename(for: delivery.filename)
        }
        return delivery
    }

    nonisolated static func renderPNGData(
        from image: UIImage,
        maxEncodedEdge: Int? = ShareImportImageTranscode.defaultMaxEncodedEdge,
        fullResolutionPixels: Int64 = ShareImportImageTranscode.extensionFullResolutionPixels
    ) throws -> Data {
        try autoreleasepool {
            let rawWidth: Int64
            let rawHeight: Int64
            if let cgImage = image.cgImage {
                rawWidth = Int64(cgImage.width)
                rawHeight = Int64(cgImage.height)
            } else {
                let scaledWidth = image.size.width * image.scale
                let scaledHeight = image.size.height * image.scale
                guard scaledWidth.isFinite, scaledHeight.isFinite, scaledWidth > 0, scaledHeight > 0 else {
                    throw KeyedImageArchiveError.decodeFailed
                }
                if scaledWidth > Double(ShareImportImageTranscode.maxInputPixels)
                    || scaledHeight > Double(ShareImportImageTranscode.maxInputPixels)
                {
                    throw ShareImportStoreError.tooLarge
                }
                rawWidth = Int64(scaledWidth.rounded())
                rawHeight = Int64(scaledHeight.rounded())
            }
            guard rawWidth > 0, rawHeight > 0 else {
                throw KeyedImageArchiveError.decodeFailed
            }
            let (pixels, overflow) = rawWidth.multipliedReportingOverflow(by: rawHeight)
            if overflow || pixels > ShareImportImageTranscode.maxInputPixels {
                throw ShareImportStoreError.tooLarge
            }

            let orientedWidth: Int64
            let orientedHeight: Int64
            if image.cgImage != nil {
                switch image.imageOrientation {
                case .left, .right, .leftMirrored, .rightMirrored:
                    orientedWidth = rawHeight
                    orientedHeight = rawWidth
                default:
                    orientedWidth = rawWidth
                    orientedHeight = rawHeight
                }
            } else {
                orientedWidth = rawWidth
                orientedHeight = rawHeight
            }

            var targetWidth = orientedWidth
            var targetHeight = orientedHeight
            var needsRedraw = image.imageOrientation != .up || image.cgImage == nil
            if let maxEncodedEdge,
               maxEncodedEdge > 0,
               pixels > fullResolutionPixels,
               max(targetWidth, targetHeight) > Int64(maxEncodedEdge)
            {
                let scaleFactor = Double(maxEncodedEdge) / Double(max(targetWidth, targetHeight))
                targetWidth = max(1, Int64((Double(targetWidth) * scaleFactor).rounded()))
                targetHeight = max(1, Int64((Double(targetHeight) * scaleFactor).rounded()))
                needsRedraw = true
            }

            let data: Data
            if needsRedraw {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = false
                if ShareImportImageTranscode.isAppExtensionProcess {
                    format.preferredRange = .standard
                }
                let targetSize = CGSize(width: CGFloat(targetWidth), height: CGFloat(targetHeight))
                data = UIGraphicsImageRenderer(size: targetSize, format: format).pngData { _ in
                    image.draw(in: CGRect(origin: .zero, size: targetSize))
                }
            } else {
                guard let encoded = image.pngData() else {
                    throw KeyedImageArchiveError.decodeFailed
                }
                data = encoded
            }
            guard !data.isEmpty else {
                throw KeyedImageArchiveError.decodeFailed
            }
            return data
        }
    }

    nonisolated private static func pngFilename(for filename: String?) -> String {
        guard let filename, !filename.isEmpty else { return "image.png" }
        let base = (filename as NSString).deletingPathExtension
        return (base.isEmpty ? "image" : base) + ".png"
    }

    nonisolated private static func parseWebPage(from item: (any NSSecureCoding)?) -> SharedWebPage? {
        guard let dictionary = item as? NSDictionary,
              let results = dictionary[NSExtensionJavaScriptPreprocessingResultsKey] as? NSDictionary
        else { return nil }
        func stringValue(_ key: String) -> String {
            guard let value = results[key] as? String else { return "" }
            return ShareImportCoordinator.stripNUL(value)
        }
        let truncated = (results["truncated"] as? Bool) ?? false
        return SharedWebPage(
            url: stringValue("URL"),
            title: stringValue("title"),
            selection: stringValue("selection"),
            text: stringValue("text"),
            truncated: truncated
        )
    }

    nonisolated private static func decodeRemoteURL(from item: (any NSSecureCoding)?) throws -> String {
        let maxBytes = 16 * 1024
        let candidate: URL?
        if let url = item as? URL {
            candidate = url
        } else if let data = item as? Data {
            guard data.count <= maxBytes else { throw ShareExtensionItemProviderError.unsupported }
            if data.starts(with: "bplist00".utf8) {
                if let archived = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: data) {
                    candidate = archived as URL
                } else if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                          let array = plist as? [Any],
                          let first = array.first as? String
                {
                    // On iOS, NSURL's NSItemProviderWriting serializes public.url as a
                    // binary plist array [relativeString, baseString] (and with UIKit loaded,
                    // an optional trailing metadata dictionary [relativeString, baseString, dict]).
                    let relative = ShareImportCoordinator.stripNUL(first).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !relative.isEmpty else { throw ShareExtensionItemProviderError.unsupported }
                    if array.count >= 2, let baseRaw = array[1] as? String, !baseRaw.isEmpty {
                        guard let base = ShareImportCoordinator.normalizedWebURL(baseRaw),
                              let resolved = URL(string: relative, relativeTo: base)?.absoluteURL
                        else { throw ShareExtensionItemProviderError.unsupported }
                        candidate = resolved
                    } else {
                        candidate = ShareImportCoordinator.normalizedWebURL(relative)
                    }
                } else {
                    throw ShareExtensionItemProviderError.unsupported
                }
            } else if let text = String(data: data, encoding: .utf8) {
                candidate = ShareImportCoordinator.normalizedWebURL(text)
            } else {
                candidate = URL(dataRepresentation: data, relativeTo: nil)
            }
        } else if let string = item as? NSString {
            let raw = string as String
            guard raw.utf8.count <= maxBytes else { throw ShareExtensionItemProviderError.unsupported }
            candidate = ShareImportCoordinator.normalizedWebURL(raw)
        } else {
            throw ShareExtensionItemProviderError.unsupported
        }
        guard let candidate,
              let normalized = ShareImportCoordinator.normalizedWebURLString(candidate.absoluteString),
              normalized.utf8.count <= maxBytes
        else { throw ShareExtensionItemProviderError.unsupported }
        return normalized
    }

    func loadText() async throws -> String {
        guard let identifier, ShareImportCoordinator.isPlainTextContentType(identifier) else {
            throw ShareExtensionItemProviderError.unsupported
        }
        // A file-backed text provider can be inspected without loading its whole payload into memory.
        do {
            return try await self.load { request in
                self.provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                    request.receive {
                        if let error { throw error }
                        guard let url else { throw ShareExtensionItemProviderError.missingFile }
                        return try Self.readText(url, identifier: identifier)
                    }
                }
            }
        } catch ShareImportStoreError.tooLarge {
            throw ShareImportStoreError.tooLarge
        } catch {
            return try await self.load { request in
                self.provider.loadItem(forTypeIdentifier: identifier, options: nil) { item, error in
                    request.receive {
                        if let error { throw error }
                        if let text = item as? NSString {
                            guard text.length <= ShareNotePackage.maxBodyBytes else { throw ShareImportStoreError.tooLarge }
                            return text as String
                        }
                        if let url = item as? URL { return try Self.readText(url, identifier: identifier) }
                        if let bytes = item as? Data {
                            guard bytes.count <= ShareNotePackage.maxBodyBytes else { throw ShareImportStoreError.tooLarge }
                            return try Self.decodeText(bytes, identifier: identifier)
                        }
                        throw ShareExtensionItemProviderError.textDecodeFailed
                    }
                }
                return nil
            }
        }
    }

    nonisolated private static func readText(_ url: URL, identifier: String) throws -> String {
        guard url.isLocalShareFile else { throw ShareExtensionItemProviderError.missingFile }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bytes = try ShareNotePackage.readBody(at: url)
        return try decodeText(bytes, identifier: identifier)
    }

    nonisolated private static func decodeText(_ bytes: Data, identifier: String) throws -> String {
        if bytes.starts(with: "bplist00".utf8) {
            guard let value = try NSKeyedUnarchiver.unarchivedObject(ofClass: NSString.self, from: bytes),
                  value.length <= ShareNotePackage.maxBodyBytes else { throw ShareExtensionItemProviderError.textDecodeFailed }
            return value as String
        }
        let encoding: String.Encoding = identifier.hasPrefix("public.utf16") ? .utf16 : .utf8
        guard let text = String(data: bytes, encoding: encoding) else { throw ShareExtensionItemProviderError.textDecodeFailed }
        return text
    }

    private func load<Value: Sendable>(
        _ start: (ShareProviderRequest<Value>) -> Progress?
    ) async throws -> Value {
        let request = ShareProviderRequest<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard request.begin(continuation) else { return }
                DispatchQueue.global().asyncAfter(deadline: .now() + self.timeout) { request.cancel() }
                request.track(start(request))
            }
        } onCancel: { request.cancel() }
    }
}

extension URL {
    nonisolated var isLocalShareFile: Bool {
        isFileURL && path.hasPrefix("/") && (host == nil || host == "" || host == "localhost")
    }
}

// A provider owns its temporary URL only inside the callback. Claim the continuation before any
// I/O, so a late callback cannot write into an aborted staging directory. Once copying, completion
// belongs to the callback: a progressing large file is allowed to finish.
nonisolated private final class ShareProviderRequest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var progress: Progress?
    private var cancelled = false

    func begin(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        let ready = lock.withLock {
            guard !cancelled else { return false }
            self.continuation = continuation
            return true
        }
        if !ready { continuation.resume(throwing: CancellationError()) }
        return ready
    }

    func track(_ progress: Progress?) {
        let cancel = lock.withLock {
            self.progress = continuation == nil ? nil : progress
            return cancelled
        }
        if cancel { progress?.cancel() }
    }

    func cancel() {
        let (continuation, progress) = lock.withLock {
            self.cancelled = true
            defer { self.continuation = nil; self.progress = nil }
            return (self.continuation, self.progress)
        }
        continuation?.resume(throwing: CancellationError())
        progress?.cancel()
    }

    func receive(_ body: () throws -> Value) {
        let continuation = lock.withLock {
            defer { self.continuation = nil; self.progress = nil }
            return self.continuation
        }
        guard let continuation else { return }
        continuation.resume(with: Result { try body() })
    }
}

private enum KeyedImageArchiveError: Error {
    case decodeFailed
}

enum ShareExtensionItemProviderError: Error {
    case unsupported
    case missingFile
    case textDecodeFailed
}
