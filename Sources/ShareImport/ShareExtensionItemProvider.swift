// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UniformTypeIdentifiers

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
                        return try Self.read(url: url, inPlace: true, sink: sink)
                    }
                }
                return nil
            }
        }
        do {
            return try await self.load { request in
                self.provider.loadInPlaceFileRepresentation(forTypeIdentifier: identifier) { url, inPlace, error in
                    request.receive {
                        if let error { throw error }
                        return try Self.read(url: url, inPlace: inPlace, sink: sink)
                    }
                }
            }
        } catch let error as ShareImportStoreError where error == .noRoom || error == .tooLarge {
            throw error
        } catch let error as ShareNoteIntakeError {
            throw error
        } catch {
            return try await self.load { request in
                self.provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                    request.receive {
                        if let error { throw error }
                        return try Self.read(url: url, inPlace: false, sink: sink)
                    }
                }
            }
        }
    }

    nonisolated private static func read(url: URL?, inPlace: Bool, sink: any ShareFileSink) throws -> ShareFileDelivery {
        guard let url, url.isLocalShareFile else { throw ShareExtensionItemProviderError.missingFile }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard inPlace else { return try sink.consume(sourceURL: url, isInPlace: false) }
        var error: NSError?
        var result: Result<ShareFileDelivery, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { readable in
            result = Result { try sink.consume(sourceURL: readable, isInPlace: true) }
        }
        if let error { throw error }
        guard let result else { throw ShareExtensionItemProviderError.missingFile }
        return try result.get()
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

enum ShareExtensionItemProviderError: Error {
    case unsupported
    case missingFile
    case textDecodeFailed
}
