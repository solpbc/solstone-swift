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
            AppStrings.joinedMiddleDot([
                AppStrings.ios_share_savedcount(saved),
                AppStrings.ios_share_couldntcount(failed),
            ])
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
        await acceptWithFilename(provider: provider, item: item).result
    }

    private func acceptWithFilename(provider: any ShareItemProvider, item: ShareExtensionItem? = nil) async -> (result: ShareImportResult, filename: String?) {
        let alternatives = provider.representations()
        guard !alternatives.isEmpty else { return (fail(.unsupported), nil) }
        var firstFailure: ShareImportFailure?
        for representation in alternatives {
            if Task.isCancelled { return (fail(.unreadable), nil) }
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
                    if item?.matchesText(text) == true { return (.dropped, nil) }
                    return (try stageText(text), nil)
                }
                return try await stageFile(representation, type: contentType, name: name, item: item)
            } catch {
                let reason = failure(from: error)
                if reason == .noRoom || Task.isCancelled { return (fail(reason), nil) }
                if firstFailure == nil || reason == .incompleteNote || reason == .folder { firstFailure = reason }
            }
        }
        return (fail(firstFailure ?? .unsupported), nil)
    }

    private func stageFile(_ provider: any ShareItemProvider, type contentType: String, name: String?, item: ShareExtensionItem?) async throws -> (result: ShareImportResult, filename: String?) {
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
        if try item?.takeMatchingAttachment(at: handle.stagingRawURL, bytes: delivery.byteCount) == true { return (.dropped, delivery.filename) }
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
        return (.success(itemID), delivery.filename)
    }

    func accept(item: ShareExtensionItem) async -> [ShareExtensionItem.Outcome] {
        await accept(items: [item])
    }

    func accept(items: [ShareExtensionItem]) async -> [ShareExtensionItem.Outcome] {
        struct DeferredWebItem {
            let item: ShareExtensionItem
            let webPageProviders: [ShareExtensionItemProvider]
            let urlProviders: [ShareExtensionItemProvider]
            let snippetProviders: [ShareExtensionItemProvider]
        }

        var outcomes: [ShareExtensionItem.Outcome] = []
        var hadAuxiliaryMetadata = false
        var auxiliaryFallbackName: String?
        var savedConcreteFile = false
        var deferredWebItems: [DeferredWebItem] = []

        func recordFilenameVariants(_ raw: String?, into set: inout Set<String>) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
            set.insert(trimmed)
            let stem = (trimmed as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stem.isEmpty { set.insert(stem) }
        }

        func isSnippetOnly(_ provider: ShareExtensionItemProvider) -> Bool {
            let types = provider.representations().compactMap { $0.registeredContentType() }
            guard let first = types.first else { return false }
            let ext = ((provider.suggestedFilename() ?? "") as NSString).pathExtension
            return Self.isSnippetType(first) && handoff == nil && ext.isEmpty
        }

        for item in items {
            if Task.isCancelled { return outcomes }
            if (item.body?.length ?? 0) > ShareNotePackage.maxBodyBytes || (item.title?.utf8.count ?? 0) > ShareNotePackage.maxBodyBytes {
                outcomes.append((nil, fail(.tooLarge)))
                continue
            }
            let auxiliaryProviders = item.providers.filter(\.isAuxiliaryMetadata)
            let activeProviders = item.providers.filter { !$0.isAuxiliaryMetadata }
            let webPageProviders = auxiliaryProviders.filter(\.hasWebPagePropertyList)
            let urlProviders = auxiliaryProviders.filter(\.hasRemoteURL)
            if !auxiliaryProviders.isEmpty {
                hadAuxiliaryMetadata = true
                if auxiliaryFallbackName == nil { auxiliaryFallbackName = item.title }
            }
            if activeProviders.isEmpty, !auxiliaryProviders.isEmpty, !item.hasEmbeddedAttachment {
                if !webPageProviders.isEmpty || !urlProviders.isEmpty {
                    deferredWebItems.append(DeferredWebItem(
                        item: item,
                        webPageProviders: webPageProviders,
                        urlProviders: urlProviders,
                        snippetProviders: []
                    ))
                }
                continue
            }
            if !item.hasEmbeddedAttachment {
                do {
                    if let drawing = try await item.directDrawing(from: activeProviders) {
                        let id = try await stageNote { folder in
                            let attachments = folder.appendingPathComponent("Attachments", isDirectory: true)
                            try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
                            let sink = ShareNoteAssetSink(destination: attachments.appendingPathComponent(drawing.name))
                            _ = try await drawing.provider.deliverFile(to: sink)
                            try Data(drawing.markdown.utf8).write(to: folder.appendingPathComponent(drawing.noteTitle + ".md"))
                        }
                        savedConcreteFile = true
                        outcomes.append((drawing.noteTitle, .success(id)))
                        continue
                    }
                } catch {
                    let names = activeProviders.compactMap { $0.suggestedFilename() }
                    outcomes.append((item.title ?? names.first, fail(.incompleteNote)))
                    continue
                }
            }
            if item.hasEmbeddedAttachment {
                do {
                    let id = try await stageNote { folder in try item.writeEmbeddedNote(in: folder) }
                    savedConcreteFile = true
                    outcomes.append((item.title, .success(id)))
                } catch {
                    outcomes.append((item.title, fail(failure(from: error))))
                    continue
                }
                for provider in activeProviders {
                    if Task.isCancelled { return outcomes }
                    outcomes.append((provider.suggestedFilename() ?? item.title, await accept(provider: provider, item: item)))
                }
                continue
            }

            let fileProviders = activeProviders.filter { !isSnippetOnly($0) }
            let snippetProviders = activeProviders.filter { isSnippetOnly($0) }
            if fileProviders.isEmpty, !webPageProviders.isEmpty || !urlProviders.isEmpty {
                deferredWebItems.append(DeferredWebItem(
                    item: item,
                    webPageProviders: webPageProviders,
                    urlProviders: urlProviders,
                    snippetProviders: snippetProviders
                ))
                continue
            }
            var fileNames = Set<String>()
            for provider in fileProviders {
                if Task.isCancelled { return outcomes }
                recordFilenameVariants(provider.suggestedFilename(), into: &fileNames)
                let (result, landedFilename) = await acceptWithFilename(provider: provider, item: item)
                recordFilenameVariants(landedFilename, into: &fileNames)
                if case .success = result { savedConcreteFile = true }
                outcomes.append((provider.suggestedFilename() ?? item.title, result))
            }
            let trimmedText = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedText.isEmpty, !(!fileProviders.isEmpty && fileNames.contains(trimmedText)) {
                do { outcomes.append((item.title, try stageText(item.text))) }
                catch { outcomes.append((item.title, fail(failure(from: error)))) }
            }
            for provider in snippetProviders {
                if Task.isCancelled { return outcomes }
                outcomes.append((provider.suggestedFilename() ?? item.title, await accept(provider: provider, item: item)))
            }
        }

        if !deferredWebItems.isEmpty {
            if savedConcreteFile {
                for deferred in deferredWebItems where !deferred.snippetProviders.isEmpty {
                    if Task.isCancelled { return outcomes }
                    let trimmedText = deferred.item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedText.isEmpty {
                        do { outcomes.append((deferred.item.title, try stageText(deferred.item.text))) }
                        catch { outcomes.append((deferred.item.title, fail(failure(from: error)))) }
                    }
                    for provider in deferred.snippetProviders {
                        if Task.isCancelled { return outcomes }
                        outcomes.append((provider.suggestedFilename() ?? deferred.item.title, await accept(provider: provider, item: deferred.item)))
                    }
                }
            } else {
                var handledIndices = Set<Int>()
                var handledWebPageURLs = Set<String>()

                for (index, deferred) in deferredWebItems.enumerated() {
                    if Task.isCancelled { return outcomes }
                    guard !deferred.webPageProviders.isEmpty else { continue }
                    var resolvedPage: SharedWebPage?
                    for provider in deferred.webPageProviders {
                        if Task.isCancelled { return outcomes }
                        do {
                            if let page = try await provider.loadWebPage(), page.hasContent {
                                resolvedPage = page
                                break
                            }
                        } catch is CancellationError where Task.isCancelled {
                            return outcomes
                        } catch {
                            continue
                        }
                    }
                    guard let page = resolvedPage else { continue }
                    handledIndices.insert(index)
                    let normalizedURL = Self.normalizedWebURLString(page.url)
                    if let normalizedURL {
                        handledWebPageURLs.insert(normalizedURL)
                    }
                    let pageTitle = Self.stripNUL(page.title).trimmingCharacters(in: .whitespacesAndNewlines)
                    let outcomeName = (pageTitle.isEmpty ? nil : pageTitle) ?? deferred.item.title ?? normalizedURL
                    if page.truncated {
                        outcomes.append((outcomeName, fail(.tooLarge)))
                        continue
                    }
                    let formatted = Self.formatWebPage(page, normalizedURL: normalizedURL)
                    do {
                        outcomes.append((outcomeName, try stageText(formatted, filename: "shared-page.txt")))
                    } catch {
                        outcomes.append((outcomeName, fail(failure(from: error))))
                    }
                }

                for (index, deferred) in deferredWebItems.enumerated() where !handledIndices.contains(index) {
                    if Task.isCancelled { return outcomes }
                    guard !deferred.urlProviders.isEmpty || !deferred.snippetProviders.isEmpty else { continue }

                    var survivingURLs: [String] = []
                    var seenURLs = Set<String>()
                    var urlFailures: [ShareImportFailure] = []

                    for provider in deferred.urlProviders {
                        if Task.isCancelled { return outcomes }
                        do {
                            let url = try await provider.loadRemoteURL()
                            if handledWebPageURLs.contains(url) { continue }
                            if seenURLs.insert(url).inserted {
                                survivingURLs.append(url)
                            }
                        } catch {
                            if Task.isCancelled { return outcomes }
                            urlFailures.append(failure(from: error))
                        }
                    }

                    var snippetTexts: [String] = []
                    var seenSnippets = Set<String>()
                    var matchedBaseText = false
                    var snippetFailures: [(String?, ShareImportFailure)] = []
                    let baseText = Self.stripNUL(deferred.item.text).trimmingCharacters(in: .whitespacesAndNewlines)

                    for provider in deferred.snippetProviders {
                        if Task.isCancelled { return outcomes }
                        let representations = provider.representations()
                        guard !representations.isEmpty else { continue }
                        var loadedRaw: String?
                        var firstFailure: ShareImportFailure?
                        for representation in representations {
                            if Task.isCancelled { return outcomes }
                            do {
                                loadedRaw = try await deferred.item.loadText(for: provider, representation: representation)
                                break
                            } catch {
                                let reason = failure(from: error)
                                if reason == .noRoom || Task.isCancelled {
                                    firstFailure = reason
                                    break
                                }
                                if firstFailure == nil { firstFailure = reason }
                            }
                        }
                        if Task.isCancelled { return outcomes }
                        guard let raw = loadedRaw else {
                            if let firstFailure {
                                snippetFailures.append((provider.suggestedFilename() ?? deferred.item.title, firstFailure))
                            }
                            continue
                        }
                        let cleaned = Self.stripNUL(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { continue }
                        if deferred.item.matchesText(raw) || (!baseText.isEmpty && cleaned == baseText) {
                            matchedBaseText = true
                            continue
                        }
                        if seenSnippets.insert(cleaned).inserted {
                            snippetTexts.append(cleaned)
                        }
                    }

                    let hadSurvivingSnippet = !snippetTexts.isEmpty || matchedBaseText
                    if !survivingURLs.isEmpty || hadSurvivingSnippet {
                        var parts: [String] = []
                        if !baseText.isEmpty { parts.append(baseText) }
                        parts.append(contentsOf: snippetTexts)
                        let joinedText = parts.joined(separator: "\n\n")
                        for url in survivingURLs where !Self.containsURL(url, in: joinedText) {
                            parts.append(url)
                        }
                        let combined = parts.joined(separator: "\n\n")
                        let outcomeName = deferred.item.title ?? survivingURLs.first
                        do {
                            outcomes.append((outcomeName, try stageText(combined)))
                        } catch {
                            outcomes.append((outcomeName, fail(failure(from: error))))
                        }
                    }
                    for reason in urlFailures {
                        outcomes.append((deferred.item.title, fail(reason)))
                    }
                    for (name, reason) in snippetFailures {
                        outcomes.append((name, fail(reason)))
                    }
                }
            }
        }

        let counts = ShareImportCopy.batchCounts(for: outcomes.map(\.result))
        if counts.saved == 0, counts.failed == 0, hadAuxiliaryMetadata {
            return [(auxiliaryFallbackName, fail(.unsupported))]
        }
        return outcomes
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
    nonisolated static func supportedContentType(from identifiers: [String], suggestedName: String? = nil) -> String? {
        orderedTypes(identifiers, suggestedName: suggestedName).first
    }

    nonisolated static func orderedTypes(_ identifiers: [String], suggestedName: String? = nil) -> [String] {
        if identifiers.contains(where: isInvitation) { return [] }
        let hasFileURL = identifiers.contains(UTType.fileURL.identifier)
        let hasRemoteURLWithoutFileURL = !hasFileURL && identifiers.contains(where: { id in
            UTType(id)?.conforms(to: .url) == true
        })
        let hasInternalObjectWithoutFileURL = !hasFileURL && identifiers.contains(where: isInternalObject)
        let hasUnnamedPropertyListWithoutFileURL = !hasFileURL && suggestedName == nil && identifiers.contains(where: isPropertyList)
        // A local file created by NSItemProvider(contentsOf:) also advertises public.url.
        // Keep its concrete PDF, image, or other file rendition available alongside the locator.
        // When a remote URL has no local file locator, keep concrete non-preview documents/media/data
        // while excluding link previews (plain text, HTML, RTF, thumbnail images, generic data).
        // Rank a document above its rendered preview, and a named original above a snippet.
        // Preserve the sender's order among equally usable representations.
        func priority(_ id: String) -> Int {
            if id == UTType.folder.identifier { return 0 }
            if id == UTType.fileURL.identifier { return 5 }
            if id == UTType.data.identifier || id == UTType.content.identifier || id.hasPrefix("dyn.") { return 6 }
            if isSnippetType(id) { return 7 }
            if id == UTType.rtf.identifier || id == UTType.html.identifier || id == UTType.pdf.identifier { return 2 }
            if needsJPEG(id) { return 4 }
            if isImageContentType(id) { return 3 }
            return 1
        }
        let offersOpaquePackage = identifiers.contains {
            $0 == "com.apple.flat-rtfd" || UTType($0)?.conforms(to: .package) == true
        }
        return identifiers.enumerated().filter { _, id in
            guard isSupportedContentType(id) else { return false }
            if offersOpaquePackage && id == UTType.data.identifier { return false }
            if hasInternalObjectWithoutFileURL && (isPropertyList(id) || id == UTType.data.identifier || id == UTType.content.identifier || id.hasPrefix("dyn.")) {
                return false
            }
            if hasUnnamedPropertyListWithoutFileURL && (isPropertyList(id) || id == UTType.data.identifier || id == UTType.content.identifier || id.hasPrefix("dyn.")) {
                return false
            }
            if hasRemoteURLWithoutFileURL && isLinkPreviewRepresentation(id) {
                return false
            }
            return true
        }
            .sorted { (priority($0.element), $0.offset) < (priority($1.element), $1.offset) }.map(\.element)
    }

    nonisolated static func isInvitation(_ identifier: String) -> Bool {
        identifier.caseInsensitiveCompare("com.apple.SharedWithYou.SWCollaborationMetadata") == .orderedSame
            || identifier.caseInsensitiveCompare("com.apple.cloudkit.share") == .orderedSame
    }

    nonisolated static func isInternalObject(_ identifier: String) -> Bool {
        identifier.caseInsensitiveCompare("com.apple.mapkit.map-item") == .orderedSame
    }

    nonisolated static func isPropertyList(_ identifier: String) -> Bool {
        identifier == UTType.propertyList.identifier
            || UTType(identifier)?.conforms(to: .propertyList) == true
    }

    nonisolated static func isLinkPreviewRepresentation(_ identifier: String) -> Bool {
        if isSnippetType(identifier) || isInternalObject(identifier) || isPropertyList(identifier) { return true }
        if identifier == UTType.text.identifier
            || identifier == UTType.html.identifier
            || identifier == UTType.rtf.identifier
            || identifier == UTType.data.identifier
            || identifier == UTType.content.identifier
            || identifier == UTType.item.identifier
            || identifier.hasPrefix("dyn.") {
            return true
        }
        if isImageContentType(identifier) { return true }
        guard let type = UTType(identifier) else { return false }
        return type.conforms(to: .url)
    }

    nonisolated static func isSupportedContentType(_ identifier: String) -> Bool {
        self.importerSource(for: identifier) != nil
    }

    /// The local label an item is filed under. `quick` items go to the journal as text; every
    /// other kind goes as a file. Only a link, which is not a file, has none.
    nonisolated static func importerSource(for identifier: String) -> String? {
        if identifier == UTType.fileURL.identifier || identifier == UTType.folder.identifier { return "file" }
        if ["com.apple.rtfd", "com.apple.flat-rtfd"].contains(identifier) || isInternalObject(identifier) { return nil }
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

    nonisolated static func isImageContentType(_ identifier: String) -> Bool {
        self.isSupportedImageContentType(identifier) || UTType(identifier)?.conforms(to: .image) == true
    }

    nonisolated static func stripNUL(_ text: String) -> String {
        text.replacingOccurrences(of: "\0", with: "")
    }

    nonisolated static func normalizedWebURL(_ raw: String) -> URL? {
        let cleaned = Self.stripNUL(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty
        else { return nil }
        return url
    }

    nonisolated static func normalizedWebURLString(_ raw: String) -> String? {
        Self.normalizedWebURL(raw)?.absoluteString
    }

    nonisolated static func containsURL(_ url: String, in text: String) -> Bool {
        guard !url.isEmpty, !text.isEmpty else { return false }
        let leadingDelimiters: Set<Character> = ["(", "[", "{", "<", "\"", "'"]
        let trailingDelimiters: Set<Character> = [")", "]", "}", ">", "\"", "'"]
        let trailingPunctuation: Set<Character> = [".", ",", ";", ":", "!", "?"]

        func isBoundaryBefore(_ index: String.Index) -> Bool {
            guard index > text.startIndex else { return true }
            let ch = text[text.index(before: index)]
            return ch.isWhitespace || ch.isNewline || leadingDelimiters.contains(ch)
        }

        func isBoundaryAfter(_ index: String.Index) -> Bool {
            var cursor = index
            while cursor < text.endIndex, trailingPunctuation.contains(text[cursor]) {
                cursor = text.index(after: cursor)
            }
            guard cursor < text.endIndex else { return true }
            let ch = text[cursor]
            return ch.isWhitespace || ch.isNewline || trailingDelimiters.contains(ch)
        }

        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: url, range: searchStart..<text.endIndex)
        {
            if isBoundaryBefore(range.lowerBound) && isBoundaryAfter(range.upperBound) {
                return true
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    nonisolated static func formatWebPage(_ page: SharedWebPage, normalizedURL: String?) -> String {
        let title = Self.stripNUL(page.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let url = normalizedURL ?? ""
        let selection = Self.stripNUL(page.selection).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = Self.stripNUL(page.text).trimmingCharacters(in: .whitespacesAndNewlines)

        var headerParts: [String] = []
        if !title.isEmpty { headerParts.append(title) }
        if !url.isEmpty, url != title { headerParts.append(url) }
        let header = headerParts.joined(separator: "\n")
        let body = selection.isEmpty ? text : selection

        if header.isEmpty { return body }
        if body.isEmpty { return header }
        return header + "\n\n" + body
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

    func stageText(_ text: String, filename: String = "shared-text.txt") throws -> ShareImportResult {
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
            filename: filename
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
