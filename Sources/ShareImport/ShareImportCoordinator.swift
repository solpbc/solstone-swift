// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UniformTypeIdentifiers

@MainActor
protocol ShareItemProvider: AnyObject {
    func representations() -> [any ShareItemProvider]
    func registeredContentType() -> String?
    func suggestedFilename() -> String?
    func deliverFile(to sink: any ShareFileSink) async throws -> ShareFileDelivery
    func loadText() async throws -> String
}

extension ShareItemProvider {
    func representations() -> [any ShareItemProvider] { [self] }
}

@MainActor
protocol ShareImportQueueing: AnyObject {
    func beginEnqueue() throws -> ShareImportEnqueueHandle
    func makeFileSink(
        handle: ShareImportEnqueueHandle,
        operation: ShareImportLandingOperation,
        inboundContentType: String,
        suggestedFilename: String?
    ) -> any ShareFileSink
    func commitEnqueue(
        handle: ShareImportEnqueueHandle,
        delivery: ShareFileDelivery,
        source: String,
        targetJournal: String,
        originApp: String?,
        handoff: ShareImportHandoff?
    ) throws -> UUID
    func abortEnqueue(_ handle: ShareImportEnqueueHandle)
}

extension ShareImportQueueing {
    func commitEnqueue(
        handle: ShareImportEnqueueHandle,
        delivery: ShareFileDelivery,
        source: String,
        targetJournal: String,
        originApp: String?
    ) throws -> UUID {
        try self.commitEnqueue(
            handle: handle,
            delivery: delivery,
            source: source,
            targetJournal: targetJournal,
            originApp: originApp,
            handoff: nil
        )
    }
}

extension ShareImportStore: ShareImportQueueing {}

/// What the journal's import page asked for when it handed a pick to the app: the import
/// area and the page's context object, kept as the JSON text the page sent. Both ride to
/// the journal with the file, unchanged.
nonisolated struct ShareImportHandoff: Equatable, Sendable {
    let area: String
    let context: String
}

nonisolated enum ShareImportCopy {
    static let dismiss = AppStrings.ios_app_dismiss()
    static let savedAccessibilityLabel = AppStrings.ios_shareimportcoordinator_saved()

    static func failureMessage(plainReason: String) -> String {
        AppStrings.ios_share_failuremessage("\(plainReason)")
    }

    static func batchCounts(for results: [ShareImportResult]) -> (saved: Int, failed: Int) {
        var saved = 0
        var failed = 0
        for result in results {
            switch result {
            case .success:
                saved += 1
            case .failure:
                failed += 1
            case .dropped:
                break
            }
        }
        return (saved, failed)
    }

    static func batchStatus(saved: Int, failed: Int) -> String {
        switch (saved, failed) {
        case (0, 0):
            ""
        case (1, 0):
            Self.savedAccessibilityLabel
        case (let saved, 0) where saved > 1:
            AppStrings.ios_share_batchstatus2_native("\(saved)", "\(saved)")
        case (let saved, let failed) where saved > 0 && failed > 0:
            AppStrings.ios_share_batchstatus3_native("\(saved)", "\(failed)")
        case (0, 1):
            // The caller renders the single failed item's reason-rich copy directly.
            ""
        case (0, let failed) where failed > 1:
            AppStrings.ios_share_batchstatus_native("\(failed)")
        default:
            ""
        }
    }
}

nonisolated enum ShareImportFailure: Equatable, Sendable {
    case noRoom
    case tooLarge
    case unreadable
    case unsupported
    case protected
    case undecodable
    case folder
    case incompleteNote

    var plainReason: String {
        switch self {
        case .folder:
            AppStrings.ios_share_folder()
        case .incompleteNote:
            AppStrings.ios_share_incompletenote()
        case .noRoom:
            AppStrings.ios_share_plainreason3()
        case .tooLarge:
            AppStrings.ios_share_plainreasontoolarge()
        case .unreadable:
            AppStrings.ios_share_plainreason()
        case .unsupported:
            AppStrings.ios_share_plainreason5()
        case .protected:
            AppStrings.ios_share_plainreason4()
        case .undecodable:
            AppStrings.ios_share_plainreason2()
        }
    }

    var message: String {
        switch self {
        case .folder, .incompleteNote: self.plainReason
        default: ShareImportCopy.failureMessage(plainReason: self.plainReason)
        }
    }
}

nonisolated enum ShareImportEvent: Equatable, Sendable {
    case resolved
    case precheckPassed
    case enqueueStarted
    case enqueueSucceeded(UUID)
    case saveCommitted
    case failed(ShareImportFailure)
}

nonisolated enum ShareImportResult: Equatable, Sendable {
    case success(UUID)
    case failure(ShareImportFailure)
    case dropped

    var failureMessage: String? {
        switch self {
        case .success, .dropped:
            nil
        case .failure(let failure):
            failure.message
        }
    }
}

@MainActor
final class ShareImportCoordinator {
    private let queue: any ShareImportQueueing
    private let originApp: String?
    private let handoff: ShareImportHandoff?
    private let recordEvent: @MainActor @Sendable (ShareImportEvent) -> Void

    /// `originApp` names where every item in this batch came from, when the app knows it (see `ShareImportOrigin`).
    /// `handoff` is set when the journal's import page asked for these items.
    init(
        queue: any ShareImportQueueing,
        originApp: String? = nil,
        handoff: ShareImportHandoff? = nil,
        recordEvent: @escaping @MainActor @Sendable (ShareImportEvent) -> Void = { _ in }
    ) {
        self.queue = queue
        self.originApp = originApp
        self.handoff = handoff
        self.recordEvent = recordEvent
    }

    func accept(provider: any ShareItemProvider, item: ShareExtensionItem? = nil) async -> ShareImportResult {
        let alternatives = provider.representations()
        guard !alternatives.isEmpty else { return fail(.unsupported) }
        var firstFailure: ShareImportFailure?
        for representation in alternatives {
            if Task.isCancelled { return fail(.unreadable) }
            guard let contentType = representation.registeredContentType(), Self.importerSource(for: contentType) != nil else { continue }
            if firstFailure == nil { emit(.resolved) }
            let name = representation.suggestedFilename()
            do {
                if Self.isSnippetType(contentType), handoff == nil, ((name ?? "") as NSString).pathExtension.isEmpty {
                    // A text preview cannot stand in for an incomplete compound document.
                    if firstFailure == .folder || firstFailure == .incompleteNote { break }
                    let text: String
                    if let item {
                        text = try await item.loadText(for: provider, representation: representation)
                    } else {
                        text = try await representation.loadText()
                    }
                    if item?.matchesText(text) == true { return .dropped }
                    return try stageText(text)
                }
                return try await stageFile(representation, type: contentType, name: name, item: item)
            } catch {
                let reason = failure(from: error)
                if reason == .noRoom || Task.isCancelled { return fail(reason) }
                if firstFailure == nil || reason == .incompleteNote || reason == .folder { firstFailure = reason }
            }
        }
        return fail(firstFailure ?? .unsupported)
    }

    private func stageFile(_ provider: any ShareItemProvider, type contentType: String, name: String?, item: ShareExtensionItem?) async throws -> ShareImportResult {
        let handle = try self.queue.beginEnqueue()
        var committed = false
        defer { if !committed { self.queue.abortEnqueue(handle) } }
        let sink = self.queue.makeFileSink(
            handle: handle,
            operation: Self.needsJPEG(contentType) ? .transcodeToJPEG : .copy,
            inboundContentType: contentType,
            suggestedFilename: name
        )
        let delivery = try await provider.deliverFile(to: sink)
        try Task.checkCancellation()
        if try item?.takeMatchingAttachment(at: handle.stagingRawURL, bytes: delivery.byteCount) == true { return .dropped }
        let importerSource = Self.importerSource(for: delivery.contentType) ?? "file"
        self.emit(.precheckPassed)
        self.emit(.enqueueStarted)
        let itemID = try self.queue.commitEnqueue(
            handle: handle,
            delivery: delivery,
            // A handed-off text file goes as a file, so the journal keeps its name.
            source: importerSource == "quick" ? "file" : importerSource,
            targetJournal: "",
            originApp: self.originApp,
            handoff: self.handoff
        )
        committed = true
        self.emit(.enqueueSucceeded(itemID))
        return .success(itemID)
    }

    func accept(item: ShareExtensionItem) async -> [ShareExtensionItem.Outcome] {
        if item.providers.contains(where: { $0.isWebOrInvitation }) { return [(item.title, fail(.unsupported))] }
        var results: [ShareExtensionItem.Outcome] = []
        if (item.body?.length ?? 0) > ShareNotePackage.maxBodyBytes || (item.title?.utf8.count ?? 0) > ShareNotePackage.maxBodyBytes {
            return [(nil, fail(.tooLarge))]
        }
        let hasFiles = !item.providers.isEmpty
        let names = item.providers.compactMap { $0.suggestedFilename() }
        if !item.hasEmbeddedAttachment {
            do {
                if let drawing = try await item.directDrawing() {
                    let id = try await stageNote { folder in
                        let attachments = folder.appendingPathComponent("Attachments", isDirectory: true)
                        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
                        let sink = ShareNoteAssetSink(destination: attachments.appendingPathComponent(drawing.name))
                        _ = try await drawing.provider.deliverFile(to: sink)
                        try Data(drawing.markdown.utf8).write(to: folder.appendingPathComponent(drawing.noteTitle + ".md"))
                    }
                    return [(drawing.noteTitle, .success(id))]
                }
            } catch {
                return [(item.title ?? names.first, fail(.incompleteNote))]
            }
        }
        if item.hasEmbeddedAttachment {
            do {
                let id = try await stageNote { folder in try item.writeEmbeddedNote(in: folder) }
                results.append((item.title, .success(id)))
            } catch {
                return [(item.title, fail(failure(from: error)))]
            }
        } else if !item.text.isEmpty, !(hasFiles && names.contains(item.text)) {
            do { results.append((item.title, try stageText(item.text))) }
            catch { results.append((item.title, fail(failure(from: error)))) }
        }
        for provider in item.providers {
            results.append((provider.suggestedFilename() ?? item.title, await accept(provider: provider, item: item)))
        }
        return results
    }

    private func stageNote(_ write: (URL) async throws -> Void) async throws -> UUID {
        let handle = try queue.beginEnqueue()
        var committed = false
        defer { if !committed { queue.abortEnqueue(handle) } }
        let folder = handle.stagingDirectoryURL.appendingPathComponent("document", isDirectory: true)
        try await write(folder)
        try Task.checkCancellation()
        let sink = queue.makeFileSink(handle: handle, operation: .copy, inboundContentType: UTType.folder.identifier,
                                      suggestedFilename: nil)
        let delivery = try await Task.detached { try sink.consume(sourceURL: folder, isInPlace: true) }.value
        try Task.checkCancellation()
        try FileManager.default.removeItem(at: folder)
        let id = try queue.commitEnqueue(handle: handle, delivery: delivery, source: "file",
                                        targetJournal: "", originApp: originApp, handoff: handoff)
        committed = true
        return id
    }

    func saveCommitted() {
        self.emit(.saveCommitted)
    }
}

extension ShareImportCoordinator {
    func accept(providers: [any ShareItemProvider]) async -> [ShareImportResult] {
        var results: [ShareImportResult] = []
        results.reserveCapacity(providers.count)
        for provider in providers {
            results.append(await self.accept(provider: provider))
        }
        return results
    }

    /// The type an item is read as: a kind the app knows first, otherwise any file type it carries.
    nonisolated static func supportedContentType(from identifiers: [String]) -> String? {
        orderedTypes(identifiers).first
    }

    nonisolated static func orderedTypes(_ identifiers: [String]) -> [String] {
        if identifiers.contains(where: isInvitation) { return [] }
        if !identifiers.contains(UTType.fileURL.identifier), identifiers.contains(where: { id in
            UTType(id)?.conforms(to: .url) == true
        }) { return [] }
        // A local file created by NSItemProvider(contentsOf:) also advertises public.url.
        // Keep its concrete PDF, image, or other file rendition available alongside the locator.
        // Rank a document above its rendered preview, and a named original above a snippet.
        // Preserve the sender's order among equally usable representations.
        func priority(_ id: String) -> Int {
            if id == UTType.folder.identifier { return 0 }
            if id == UTType.fileURL.identifier { return 5 }
            if id == UTType.data.identifier || id == UTType.content.identifier || id.hasPrefix("dyn.") { return 6 }
            if isSnippetType(id) { return 7 }
            if id == UTType.rtf.identifier || id == UTType.html.identifier || id == UTType.pdf.identifier { return 2 }
            if needsJPEG(id) { return 4 }
            if isSupportedImageContentType(id) || UTType(id)?.conforms(to: .image) == true { return 3 }
            return 1
        }
        let offersOpaquePackage = identifiers.contains {
            $0 == "com.apple.flat-rtfd" || UTType($0)?.conforms(to: .package) == true
        }
        return identifiers.enumerated().filter {
            isSupportedContentType($0.element) && !(offersOpaquePackage && $0.element == UTType.data.identifier)
        }
            .sorted { (priority($0.element), $0.offset) < (priority($1.element), $1.offset) }.map(\.element)
    }

    nonisolated static func isInvitation(_ identifier: String) -> Bool {
        identifier.caseInsensitiveCompare("com.apple.SharedWithYou.SWCollaborationMetadata") == .orderedSame
            || identifier.caseInsensitiveCompare("com.apple.cloudkit.share") == .orderedSame
    }

    nonisolated static func isSupportedContentType(_ identifier: String) -> Bool {
        self.importerSource(for: identifier) != nil
    }

    /// The local label an item is filed under. `quick` items go to the journal as text; every
    /// other kind goes as a file. Only a link, which is not a file, has none.
    nonisolated static func importerSource(for identifier: String) -> String? {
        if identifier == UTType.fileURL.identifier || identifier == UTType.folder.identifier { return "file" }
        if ["com.apple.rtfd", "com.apple.flat-rtfd"].contains(identifier) { return nil }
        if self.isPlainTextContentType(identifier) {
            return "quick"
        }
        if identifier == "public.m4a-audio" || identifier == "audio/m4a" || identifier == "audio/mp4" {
            return "audio"
        }
        if self.isSupportedImageContentType(identifier) {
            return "image"
        }
        guard let type = UTType(identifier) else { return nil }
        if type.conforms(to: .pdf) {
            return "document"
        }
        if type.conforms(to: .audio) {
            return "audio"
        }
        if type.conforms(to: .url) || !type.conforms(to: .data) {
            return nil
        }
        return "file"
    }

    nonisolated static func isSnippetType(_ identifier: String) -> Bool {
        ["public.plain-text", "public.utf8-plain-text", "public.utf16-plain-text", "public.utf16-external-plain-text", "text/plain"].contains(identifier)
    }

    nonisolated static func isPlainTextContentType(_ identifier: String) -> Bool {
        if identifier == "public.plain-text" || identifier == "public.utf8-plain-text" || identifier == "text/plain" {
            return true
        }
        guard let type = UTType(identifier) else { return false }
        return type.conforms(to: .plainText)
    }

    nonisolated static func isSupportedImageContentType(_ identifier: String) -> Bool {
        switch identifier {
        case "public.jpeg", "public.jpg", "image/jpeg",
            "public.png", "image/png",
            "org.webmproject.webp", "public.webp", "image/webp",
            "com.compuserve.gif", "image/gif",
            "public.tiff", "image/tiff",
            "public.heic", "public.heif", "image/heic", "image/heif":
            return true
        default:
            break
        }

        guard let type = UTType(identifier) else { return false }
        return type.conforms(to: .jpeg)
            || type.conforms(to: .png)
            || type.conforms(to: .gif)
            || type.conforms(to: .tiff)
            || type.conforms(to: .heic)
            || type.conforms(to: .heif)
    }

    nonisolated static func needsJPEG(_ identifier: String) -> Bool {
        if identifier == "image/tiff" || UTType(identifier)?.conforms(to: .tiff) == true { return true }
        if identifier == "public.heic" || identifier == "public.heif" || identifier == "image/heic" || identifier == "image/heif" {
            return true
        }
        guard let type = UTType(identifier) else { return false }
        return type.conforms(to: .heic) || type.conforms(to: .heif)
    }
}

private extension ShareImportCoordinator {
    func emit(_ event: ShareImportEvent) {
        self.recordEvent(event)
    }

    func fail(_ failure: ShareImportFailure) -> ShareImportResult {
        self.emit(.failed(failure))
        return .failure(failure)
    }

    func stageText(_ text: String) throws -> ShareImportResult {
        guard text.utf8.count <= ShareNotePackage.maxBodyBytes else { throw ShareImportStoreError.tooLarge }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .dropped
        }

        let handle = try self.queue.beginEnqueue()
        var committed = false
        defer {
            if !committed {
                self.queue.abortEnqueue(handle)
            }
        }
        let textData = Data(text.utf8)
        try textData.write(to: handle.stagingRawURL, options: .atomic)
        let delivery = ShareFileDelivery(
            byteCount: Int64(textData.count),
            itemTime: Date(),
            basis: "file",
            contentType: "public.plain-text",
            filename: "shared-text.txt"
        )
        self.emit(.precheckPassed)
        self.emit(.enqueueStarted)
        let itemID = try self.queue.commitEnqueue(
            handle: handle,
            delivery: delivery,
            source: "quick",
            targetJournal: "",
            originApp: self.originApp,
            handoff: nil
        )
        committed = true
        self.emit(.enqueueSucceeded(itemID))
        return .success(itemID)
    }

    func failure(from error: Error) -> ShareImportFailure {
        if let note = error as? ShareNoteIntakeError { return note == .folder ? .folder : .incompleteNote }
        if let storeError = error as? ShareImportStoreError {
            switch storeError {
            case .noRoom:
                return .noRoom
            case .tooLarge:
                return .tooLarge
            case .protected:
                return .protected
            case .undecodable:
                return .undecodable
            case .unreadable, .writeFailed, .missingRequiredArtifact, .noteDecodeFailed, .textDecodeFailed:
                return .unreadable
            }
        }
        if case .unsupported = error as? ShareExtensionItemProviderError {
            return .unsupported
        }
        if ShareImportNoRoom.matches(error) {
            return .noRoom
        }
        return .unreadable
    }
}
