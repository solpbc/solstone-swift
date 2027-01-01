// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// The journal's import host contract (version 2): the names the page and the app agree on.
/// The bytes are pinned from the journal's repository; see `import-host-contract.provenance.txt`.
nonisolated struct JournalImportHostContract: Decodable, Equatable, Sendable {
    let version: Int
    let capability: String
    let pick: String
    let status: String
    let event: String
    let drop: String
    let unsupported: String
    let contextMaxBytes: Int
    let reply: String

    static func load(bundle: Bundle = Bundle(for: AppDelegate.self)) -> (contract: Self, json: String)? {
        guard let url = bundle.url(forResource: "import-host-contract", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let contract = try? JSONDecoder().decode(Self.self, from: data),
              contract.version == 2,
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        return (contract, json)
    }
}

/// The dashboard's tile `open`: its message tokens, from the journal's packaged contract.
/// The bytes are pinned from the journal's repository; see `tile-host-contract.provenance.txt`.
nonisolated struct JournalTileContract: Decodable, Equatable, Sendable {
    let version: Int
    let open: String
    let result: String

    static func packaged(bundle: Bundle = Bundle(for: AppDelegate.self)) -> Self? {
        guard let url = bundle.url(forResource: "tile-host-contract", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let contract = try? JSONDecoder().decode(Self.self, from: data),
              contract.version == 2, !contract.open.isEmpty, !contract.result.isEmpty
        else { return nil }
        return contract
    }
}

/// The dashboard's Back contract (version 2): the names the page and the app agree on.
/// The bytes are pinned from the journal's repository; see `back-host-contract.provenance.txt`.
nonisolated struct JournalBackContract: Decodable, Equatable, Sendable {
    let version: Int
    let capability: String
    let messageVersion: Int
    let state: String
    let states: [String]
    let read: String
    let undo: String
    let statusCapability: String
    let topFrameOnly: Bool
    let unsupported: String

    static func packaged(bundle: Bundle = Bundle(for: AppDelegate.self)) -> Self? {
        guard let url = bundle.url(forResource: "back-host-contract", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let contract = try? JSONDecoder().decode(Self.self, from: data),
              contract.version == 2,
              contract.messageVersion == 1,
              !contract.state.isEmpty,
              !contract.read.isEmpty,
              !contract.undo.isEmpty
        else { return nil }
        return contract
    }
}

/// What the journal page reports Back would undo next.
nonisolated enum JournalBackState: String, CaseIterable, Equatable, Sendable {
    case none
    case link
    case move
    case layer
}

/// Outcome of asking the journal page in one script to close an open in-page `layer`.
nonisolated enum PhoneJournalLayerCloseOutcome: Equatable, Sendable {
    /// The page confirmed an open `layer` and closed it. The journal stays open.
    case closedLayer
    /// The layer was already gone (or the page had no `layer` function / moved to `link`/`move`/`none`).
    /// The journal stays open without undoing a `link` or cancelling a `move`.
    case alreadyGone
    /// The page did not answer in time or is unavailable. Fall back to closing the journal.
    case timedOutOrUnavailable
}

/// Where a handed-off item stands, as the page hears it.
nonisolated enum JournalImportItemState: Equatable, Sendable {
    case waiting(
        deviceNoun: String? = nil,
        sizeBytes: Int64? = nil,
        bytesSent: Int64? = nil,
        bytesTotal: Int64? = nil,
        resumable: Bool? = nil,
        phase: TransferResumablePhase? = nil
    )
    case uploading(
        deviceNoun: String? = nil,
        sizeBytes: Int64? = nil,
        bytesSent: Int64? = nil,
        bytesTotal: Int64? = nil,
        resumable: Bool? = nil,
        phase: TransferResumablePhase? = nil
    )
    case attention(
        reason: String?,
        importID: String?,
        reviewRequired: Bool = false,
        reviewExpired: Bool = false,
        reasonCode: String? = nil,
        kind: String? = nil,
        retryable: Bool? = nil
    )
    case delivered(importID: String?)
    case gone

    static var waiting: JournalImportItemState {
        .waiting(deviceNoun: nil, sizeBytes: nil)
    }

    static var uploading: JournalImportItemState {
        .uploading(deviceNoun: nil, sizeBytes: nil)
    }

    var reply: [String: Any] {
        switch self {
        case .waiting(let deviceNoun, let sizeBytes, let bytesSent, let bytesTotal, let resumable, let phase):
            var object: [String: Any] = ["state": "waiting"]
            if let deviceNoun, !deviceNoun.isEmpty { object["device_noun"] = deviceNoun }
            if let sizeBytes { object["size_bytes"] = sizeBytes }
            if let bytesSent { object["bytes_sent"] = bytesSent }
            if let bytesTotal { object["bytes_total"] = bytesTotal }
            if let resumable { object["resumable"] = resumable }
            if let phase { object["phase"] = phase.rawValue }
            return object
        case .uploading(let deviceNoun, let sizeBytes, let bytesSent, let bytesTotal, let resumable, let phase):
            var object: [String: Any] = ["state": "uploading"]
            if let deviceNoun, !deviceNoun.isEmpty { object["device_noun"] = deviceNoun }
            if let sizeBytes { object["size_bytes"] = sizeBytes }
            if let bytesSent { object["bytes_sent"] = bytesSent }
            if let bytesTotal { object["bytes_total"] = bytesTotal }
            if let resumable { object["resumable"] = resumable }
            if let phase { object["phase"] = phase.rawValue }
            return object
        case .attention(let reason, let importID, let reviewRequired, let reviewExpired, let reasonCode, let kind, let retryable):
            var object: [String: Any] = [
                "state": "attention",
                "review_required": reviewRequired,
            ]
            if reviewExpired { object["review_expired"] = true }
            if let reason { object["reason"] = reason }
            if let importID { object["import_id"] = importID }
            if let reasonCode { object["reason_code"] = reasonCode }
            if let kind { object["kind"] = kind }
            if let retryable { object["retryable"] = retryable }
            return object
        case .delivered(let importID):
            var object: [String: Any] = ["state": "delivered"]
            if let importID { object["import_id"] = importID }
            return object
        case .gone:
            return ["state": "gone"]
        }
    }
}

/// What a handed-off selection became: each accepted item with its queue ID, and each refusal.
nonisolated struct JournalImportIntakeResult: Equatable, Sendable {
    struct Accepted: Equatable, Sendable {
        let item: UUID
        let name: String
        let size: Int64?
    }

    struct Refused: Equatable, Sendable {
        let name: String
        let reason: String
    }

    var accepted: [Accepted] = []
    var refused: [Refused] = []
}

/// The app's import queue as the handoff sees it: the same durable store the share sheet and
/// the import pane use, and the transfer engine that drains it.
@MainActor
protocol JournalImportIntake: AnyObject {
    func take(_ providers: [any ShareItemProvider], names: [String], handoff: ShareImportHandoff) async -> JournalImportIntakeResult
    func state(of item: UUID) async -> JournalImportItemState
}

@MainActor
final class JournalImportQueueIntake: JournalImportIntake {
    private let holder: ShareTransferHolder
    private let drainGate: ForegroundDrainGate
    private let deviceNounProvider: @MainActor () -> String

    init(
        holder: ShareTransferHolder,
        drainGate: ForegroundDrainGate,
        deviceNounProvider: @escaping @MainActor () -> String = { JournalImportQueueIntake.currentDeviceNoun() }
    ) {
        self.holder = holder
        self.drainGate = drainGate
        self.deviceNounProvider = deviceNounProvider
    }

    static func currentDeviceNoun(idiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom) -> String {
        idiom == .pad ? "ipad" : "iphone"
    }

    func take(_ providers: [any ShareItemProvider], names: [String], handoff: ShareImportHandoff) async -> JournalImportIntakeResult {
        let coordinator = ShareImportCoordinator(queue: self.holder.store, handoff: handoff)
        var result = JournalImportIntakeResult()
        for (provider, name) in zip(providers, names) {
            switch await coordinator.accept(provider: provider) {
            case .success(let item):
                let bytes = (self.holder.store.readNoteObject(
                    itemID: ShareImportStore.itemIDString(item),
                    status: .pending
                )?["bytes"] as? NSNumber)?.int64Value
                result.accepted.append(.init(item: item, name: name, size: bytes))
            case .failure(let failure):
                result.refused.append(.init(name: name, reason: failure.message))
            case .dropped:
                result.refused.append(.init(name: name, reason: ShareImportFailure.unreadable.message))
            }
        }
        if !result.accepted.isEmpty {
            // The same drain a share wakes when the app comes forward; it runs whether or not the
            // journal stays open.
            Task { [holder, drainGate] in
                await drainGate.requestDrain()
                await holder.afterImport(didSaveAtLeastOne: true)
            }
        }
        return result
    }

    func state(of item: UUID) async -> JournalImportItemState {
        let store = self.holder.store
        let itemID = ShareImportStore.itemIDString(item)
        let deviceNoun = self.deviceNounProvider()
        if let entry = try? store.loadLedger()[itemID] {
            return .delivered(importID: ShareImportID.validated(entry.serverTimestamp))
        }
        if let snapshot = await self.holder.transferEngine.itemSnapshot(itemID: item) {
            let attention = snapshot.manifest.attention
            let importID = ShareImportID.validated(attention?.importID ?? snapshot.manifest.saveThenStart?.savedTimestamp)
            let fields = try? ShareImportTransferMetadata.fields(from: snapshot.manifest)
            let sizeBytes = fields?.bytes ?? snapshot.manifest.payloadParts.first?.byteCount.map(Int64.init)
            let resumable = snapshot.resumableProgress ?? self.holder.resumableProgressByItemID[item]
            switch snapshot.state {
            case .dispatching:
                if let resumable {
                    return .uploading(
                        deviceNoun: deviceNoun,
                        sizeBytes: sizeBytes ?? resumable.bytesTotal,
                        bytesSent: resumable.bytesSent,
                        bytesTotal: resumable.bytesTotal,
                        resumable: true,
                        phase: resumable.phase
                    )
                }
                return .uploading(deviceNoun: deviceNoun, sizeBytes: sizeBytes)
            case .attention:
                if let attention, attention.isReadyToReview {
                    return .attention(
                        reason: AppStrings.ios_app_importreviewdetail(),
                        importID: importID,
                        reviewRequired: true,
                        reviewExpired: false,
                        reasonCode: TransferReasonCodes.importPreviewRequired,
                        kind: attention.importPreviewKind,
                        retryable: false
                    )
                }
                if let attention, attention.isReviewExpired {
                    return .attention(
                        reason: AppStrings.ios_app_importreviewexpired(),
                        importID: importID,
                        reviewRequired: false,
                        reviewExpired: true,
                        reasonCode: attention.journalReasonCode,
                        kind: attention.importPreviewKind,
                        retryable: true
                    )
                }
                return .attention(
                    reason: attention?.ownerFailureReason(totalBytes: sizeBytes),
                    importID: importID,
                    reviewRequired: false,
                    reviewExpired: false,
                    reasonCode: attention?.journalReasonCode,
                    kind: attention?.importPreviewKind,
                    retryable: attention?.isRetryableAttention ?? true
                )
            case .delivered:
                return .delivered(importID: importID)
            case .dropped:
                return .gone
            case .queued, .held, .paused, .salvaged, .staged:
                if let resumable {
                    return .waiting(
                        deviceNoun: deviceNoun,
                        sizeBytes: sizeBytes ?? resumable.bytesTotal,
                        bytesSent: resumable.bytesSent,
                        bytesTotal: resumable.bytesTotal,
                        resumable: true,
                        phase: .paused
                    )
                }
                return .waiting(deviceNoun: deviceNoun, sizeBytes: sizeBytes)
            }
        }
        if store.fileManager.fileExists(atPath: store.pendingItemDirectoryURL(itemID: itemID).path) {
            let sizeBytes = (store.readNoteObject(itemID: itemID, status: .pending)?["bytes"] as? NSNumber)?.int64Value
            return .waiting(deviceNoun: deviceNoun, sizeBytes: sizeBytes)
        }
        if store.fileManager.fileExists(atPath: store.failedItemDirectoryURL(itemID: itemID).path) {
            let failure = store.loadFailureRecordIfPresent(itemID: itemID, status: .failed)
            return .attention(
                reason: failure?.reason,
                importID: nil,
                reviewRequired: false,
                reviewExpired: false,
                reasonCode: nil,
                kind: nil,
                retryable: failure?.classification != .terminal
            )
        }
        return .gone
    }
}

/// A file the owner picked or dropped: read from a local copy the host owns until intake finishes.
@MainActor
final class PickedFileItemProvider: ShareItemProvider {
    private let url: URL
    private let fallbackContentType: String?

    init(url: URL, fallbackContentType: String? = nil) {
        self.url = url
        self.fallbackContentType = fallbackContentType
    }

    func registeredContentType() -> String? {
        if (try? self.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return UTType.folder.identifier
        }
        let ext = self.url.pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            return type.identifier
        }
        return self.fallbackContentType ?? UTType.data.identifier
    }

    func suggestedFilename() -> String? {
        self.url.lastPathComponent
    }

    func deliverFile(to sink: any ShareFileSink) async throws -> ShareFileDelivery {
        try sink.consume(sourceURL: self.url, isInPlace: true)
    }

    func loadText() async throws -> String {
        throw ShareExtensionItemProviderError.unsupported
    }
}

/// Stages dropped `NSItemProvider` items into a temporary directory synchronously during
/// `UIDropInteractionDelegate.dropInteraction(_:performDrop:)`. UIKit only guarantees that
/// cross-process drag representations remain valid when requested inside `performDrop`;
/// requesting them after the page's JavaScript round-trip can lose external file grants.
nonisolated final class JournalDropStaging: @unchecked Sendable {
    enum Entry: Sendable {
        case staged(url: URL, name: String, contentType: String)
        case refused(name: String, reason: String)
    }

    let directory: URL
    private let lock = NSLock()
    private var slots: [Entry?]
    private var remaining: Int
    private var completedEntries: [Entry]?
    private var continuation: CheckedContinuation<[Entry], Never>?
    private var progresses: [Progress] = []
    private var cleanupRequested = false

    private init(directory: URL, count: Int) {
        self.directory = directory
        self.slots = Array(repeating: nil, count: count)
        self.remaining = count
        if count == 0 {
            self.completedEntries = []
        }
    }

    // A journal-initiated drop requests materialized files synchronously during performDrop.
    // Directory inspection and file-URL locator resolution belong to native Share intake.
    static func contentType(for identifiers: [String], suggestedName: String? = nil) -> String? {
        ShareImportCoordinator.orderedTypes(identifiers, suggestedName: suggestedName).first { $0 != UTType.folder.identifier && $0 != UTType.fileURL.identifier }
    }

    static func start(
        providers: [NSItemProvider],
        token: String,
        maxFiles: Int,
        temporaryRoot: URL = FileManager.default.temporaryDirectory
    ) -> JournalDropStaging {
        let directory = temporaryRoot.appendingPathComponent("journal-drop-\(token)", isDirectory: true)
        let staging = JournalDropStaging(directory: directory, count: providers.count)
        let overLimit = AppStrings.ios_share_toomanyfiles(String(maxFiles))
        for (index, provider) in providers.enumerated() {
            let suggestedName = provider.suggestedName
            let fallbackName = Self.sanitizedFilename(suggestedName) ?? "item \(index + 1)"
            guard index < maxFiles else {
                staging.finishSlot(index, entry: .refused(name: fallbackName, reason: overLimit))
                continue
            }
            guard let typeIdentifier = Self.contentType(for: provider.registeredTypeIdentifiers, suggestedName: suggestedName) else {
                staging.finishSlot(index, entry: .refused(name: fallbackName, reason: ShareImportFailure.unsupported.message))
                continue
            }
            let progress = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { @Sendable sourceURL, error in
                let entry: Entry
                if staging.isCleanupRequested {
                    entry = .refused(name: fallbackName, reason: ShareImportFailure.unreadable.message)
                } else {
                    entry = Self.copyLoadedFile(
                        sourceURL: sourceURL,
                        error: error,
                        directory: directory,
                        index: index,
                        suggestedName: suggestedName,
                        fallbackName: fallbackName,
                        contentType: typeIdentifier
                    )
                }
                staging.finishSlot(index, entry: entry)
            }
            staging.recordProgress(progress)
        }
        return staging
    }

    func waitForEntries() async -> [Entry] {
        await withCheckedContinuation { continuation in
            self.lock.lock()
            if let completed = self.completedEntries {
                self.lock.unlock()
                continuation.resume(returning: completed)
                return
            }
            self.continuation = continuation
            self.lock.unlock()
        }
    }

    func cancelAndCleanup() {
        self.lock.lock()
        self.cleanupRequested = true
        let progresses = self.progresses
        self.progresses = []
        let done = self.remaining == 0
        let directory = self.directory
        self.lock.unlock()
        for progress in progresses {
            progress.cancel()
        }
        if done {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private var isCleanupRequested: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.cleanupRequested
    }

    private func recordProgress(_ progress: Progress) {
        self.lock.lock()
        let shouldCancel = self.cleanupRequested
        if !shouldCancel, self.remaining > 0 {
            self.progresses.append(progress)
        }
        self.lock.unlock()
        if shouldCancel {
            progress.cancel()
        }
    }

    private func finishSlot(_ index: Int, entry: Entry) {
        self.lock.lock()
        self.slots[index] = entry
        self.remaining -= 1
        guard self.remaining == 0 else {
            self.lock.unlock()
            return
        }
        let completed = self.slots.compactMap { $0 }
        self.completedEntries = completed
        self.progresses = []
        let continuation = self.continuation
        self.continuation = nil
        let shouldDelete = self.cleanupRequested
        let directory = self.directory
        self.lock.unlock()

        if shouldDelete {
            try? FileManager.default.removeItem(at: directory)
        }
        continuation?.resume(returning: completed)
    }

    private static func copyLoadedFile(
        sourceURL: URL?,
        error: (any Error)?,
        directory: URL,
        index: Int,
        suggestedName: String?,
        fallbackName: String,
        contentType: String
    ) -> Entry {
        if let error {
            let failure: ShareImportFailure = ShareImportNoRoom.matches(error) ? .noRoom : .unreadable
            return .refused(name: fallbackName, reason: failure.message)
        }
        guard let sourceURL, sourceURL.isLocalShareFile else {
            return .refused(name: fallbackName, reason: ShareImportFailure.unreadable.message)
        }
        let filename = Self.stagedFilename(suggestedName: suggestedName, sourceURL: sourceURL, fallbackIndex: index)
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        if let size = Self.fileByteCount(at: sourceURL), size > ShareImportFileSink.maxFileBytes {
            return .refused(name: filename, reason: ShareImportFailure.tooLarge.message)
        }
        let slotDirectory = directory.appendingPathComponent("\(index)", isDirectory: true)
        let destinationURL = slotDirectory.appendingPathComponent(filename)
        do {
            try FileManager.default.createDirectory(at: slotDirectory, withIntermediateDirectories: true)
            try FoundationShareImportPayloadIO().copyItem(at: sourceURL, to: destinationURL)
            return .staged(url: destinationURL, name: filename, contentType: contentType)
        } catch {
            let failure: ShareImportFailure = ShareImportNoRoom.matches(error) ? .noRoom : .unreadable
            return .refused(name: filename, reason: failure.message)
        }
    }

    private static func fileByteCount(at url: URL) -> Int64? {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            return Int64(size)
        }
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    static func stagedFilename(suggestedName: String?, sourceURL: URL, fallbackIndex: Int) -> String {
        let sourceName = Self.sanitizedFilename(sourceURL.lastPathComponent)
        let sourceExtension = sourceName.map { ($0 as NSString).pathExtension } ?? ""
        if let suggested = Self.sanitizedFilename(suggestedName) {
            if !(suggested as NSString).pathExtension.isEmpty || sourceExtension.isEmpty {
                return suggested
            }
            return "\(suggested).\(sourceExtension)"
        }
        return sourceName ?? "item-\(fallbackIndex + 1)"
    }

    static func sanitizedFilename(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let leaf = URL(fileURLWithPath: trimmed).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", leaf != "/" else { return nil }
        return leaf
    }
}

/// The app side of the journal's import handoff. The journal's own pages, in the journal
/// pane's top document on the paired journal's exact origin, may ask the app to pick files and
/// queue them for the journal. The page never sees a path, the bytes or the pairing credential;
/// it gets queue item IDs, display names and their progress.
@MainActor
final class JournalImportHost: NSObject, WKScriptMessageHandlerWithReply, UIDocumentPickerDelegate, UIDropInteractionDelegate {
    static let handlerName = "journalImport"
    private static let maxPacketBytes = 65536
    private static let maxFiles = 64

    let contract: JournalImportHostContract
    private let contractJSON: String
    private(set) var authHost: JournalAuthHost?
    private(set) var exportHost: JournalExportHost?
    private let origin: JournalWebNavigationPolicy.Authority
    private let intake: (any JournalImportIntake)?
    private let presentPicker: @MainActor (UIViewController) -> Bool
    private weak var webView: WKWebView?
    private weak var installedController: WKUserContentController?
    private var installedUserScript: WKUserScript?
    private var installedTileScriptState: (on: Bool, typesLiteral: String)?
    private let tileAvailabilityEventName = "solstone-tile-availability-\(UUID().uuidString.lowercased())"
    private weak var dropView: UIView?
    private var dropInteraction: UIDropInteraction?
    var dashboard: DashboardAdmission?
    /// Set before `install`. Nil offers the page no handshake at all.
    var continuity: JournalContinuity? {
        didSet {
            self.continuity?.onChange = { [weak self] in self?.publishContinuity() }
            self.continuity?.onNextDocument = { [weak self] in
                guard let self, !self.isTornDown, let controller = self.webView?.configuration.userContentController else { return }
                self.replaceAdapterScript(in: controller)
            }
        }
    }
    /// The last check of which document is on screen. Each waits for the one before, so the
    /// page's messages are taken in the order it sent them.
    private var documentCheck: Task<Bool, Never>?
    var onNoticeSelection: (@MainActor (NoticeSelection?, String?) -> Void)?
    /// The dashboard's tile `open`, offered only while the paired journal says it has tiles.
    var tileContract: JournalTileContract? = .packaged()
    var tilesAvailable: @MainActor () -> Bool = { WebTileOpener.shared.tilesAvailable }
    var openTileAction: @MainActor (String, DashboardAdmission?) async -> WebTileOpenResult = { tileId, page in
        await WebTileOpener.shared.openFromDashboard(tileId: tileId, page: page)
    }
    /// Set before `install` to advertise `back.state` and track open in-page layers.
    var backContract: JournalBackContract? = nil
    private(set) var backState: JournalBackState = .none
    private(set) var backDocumentID: String?
    /// Injectable JS evaluator for `closeOpenLayerIfPresent`, overridden only in timeout tests.
    var evaluateLayerCloseScript: @MainActor (WKWebView, String, @escaping @MainActor (Any?, (any Error)?) -> Void) -> Void = { webView, script, completion in
        webView.evaluateJavaScript(script, completionHandler: completion)
    }
    private var backNavigationGeneration: UInt64 = 0
    private var backStateSequence: UInt64 = 0
    private var backCloseEpoch: UInt64 = 0
    private var policyDocument: String?
    private var mayShowNoteAsset = false
    private var noteAsset: URL?
    private var idleTask: Task<Void, Never>?
    private var assetTouch: TouchDownWatcher?
    private var assetScroll: UIPanGestureRecognizer?
    var assetIdle = WebTileIdleWatch()
    var returnForPIN: (() -> Void)?
    private var dashboardSequence = 0
    private var navigationGeneration = 0
    private var screenLockPending = false
    private var lastTileUse: ContinuousClock.Instant?
    private var panelCover: UIWindow?
    private var documentID: String?
    private var documentGeneration = 0
    private var pageReady = false
    /// Files the queue took from this web view's pages, until each is done. In memory only.
    private var handedOver: [[String: String]] = []
    private var busy = false
    private var pickerContinuation: CheckedContinuation<[URL]?, Never>?
    private var pendingDrop: (token: String, staging: JournalDropStaging)?
    private var pendingDropExpiryTask: Task<Void, Never>?
    var dropLifetime: Duration = .seconds(60)
    var hasPendingDrop: Bool { self.pendingDrop != nil }
    private var isTornDown = false

    /// `nil` when the bundle has no usable contract or the entry address has no origin, so the
    /// page sees no capability and keeps its own upload.
    init?(
        entryURL: URL,
        intake: (any JournalImportIntake)?,
        bundle: Bundle = Bundle(for: AppDelegate.self),
        presentPicker: (@MainActor (UIViewController) -> Bool)? = nil,
        authRunner: (any JournalAuthSessionRunning)? = nil,
        exportTransferManager: JournalExportTransferManager? = nil,
        exportLiveBaseURL: (@MainActor () -> URL?)? = nil,
        exportTransportKind: (@MainActor () -> String?)? = nil,
        exportFolderPicker: JournalExportFolderPickerPresenter? = nil
    ) {
        guard let loaded = JournalImportHostContract.load(bundle: bundle),
              let origin = JournalWebNavigationPolicy.authority(for: entryURL),
              origin.scheme == "http" || origin.scheme == "https"
        else { return nil }
        self.contract = loaded.contract
        self.contractJSON = loaded.json
        self.origin = origin
        self.intake = intake
        self.presentPicker = presentPicker ?? { _ in false }
        super.init()
        if let loadedAuth = JournalAuthHostContract.load(bundle: bundle) {
            self.authHost = JournalAuthHost(
                contract: loadedAuth.contract,
                contractJSON: loadedAuth.json,
                runner: authRunner ?? LiveJournalAuthSessionRunner(),
                anchorProvider: { [weak self] in self?.webView?.window }
            )
        }
        if let exportTransferManager, let loadedExport = JournalExportHostContract.load(bundle: bundle) {
            self.exportHost = JournalExportHost(
                contract: loadedExport.contract,
                contractJSON: loadedExport.json,
                manager: exportTransferManager,
                liveBaseURL: exportLiveBaseURL ?? { [entryURL] in entryURL },
                transportKind: exportTransportKind ?? { nil },
                pickFolder: exportFolderPicker ?? { [weak self] in
                    await JournalExportFolderPicker().present(over: self?.webView?.window?.rootViewController)
                }
            )
        }
    }

    var originString: String {
        let defaultPort = self.origin.scheme == "https" ? 443 : 80
        let port = self.origin.port == defaultPort ? "" : ":\(self.origin.port)"
        return "\(self.origin.scheme)://\(self.origin.host)\(port)"
    }

    /// Installs the handler and the top-document adapter. Call before the web view is created.
    func install(in controller: WKUserContentController) {
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
        self.installedController = controller
        let initialOn = self.tileContract != nil && self.tilesAvailable()
        let script = WKUserScript(
            source: self.adapterScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        self.installedUserScript = script
        self.installedTileScriptState = (on: initialOn, typesLiteral: self.packagedTileTypesLiteral)
        controller.addUserScript(script)
    }

    /// Updates both the document-start adapter (for subsequent reloads) and the live top document
    /// so `window.solstoneJournalHost.types` tracks current tile availability without reloading.
    func syncTilesAvailability() {
        guard !self.isTornDown else { return }
        let currentOn = self.tileContract != nil && self.tilesAvailable()
        let currentTypesLiteral = self.packagedTileTypesLiteral
        if let controller = self.installedController,
           self.installedUserScript == nil
            || self.installedTileScriptState?.on != currentOn
            || self.installedTileScriptState?.typesLiteral != currentTypesLiteral
        {
            self.replaceAdapterScript(in: controller)
        }
        guard let webView = self.webView else { return }
        let origin = Self.jsString(self.originString)
        let eventName = Self.jsString(self.tileAvailabilityEventName)
        let script = """
        if (window === window.top && location.origin === \(origin)) {
          window.dispatchEvent(new CustomEvent(\(eventName),{detail:{on:\(currentOn ? "true" : "false")}}));
        }
        """
        webView.evaluateJavaScript(script, in: nil, in: .page) { _ in }
    }

    /// Documents loaded from now on start with the app's present state.
    private func replaceAdapterScript(in controller: WKUserContentController) {
        let preserved = controller.userScripts.filter { $0 !== self.installedUserScript }
        controller.removeAllUserScripts()
        for script in preserved {
            controller.addUserScript(script)
        }
        let updated = WKUserScript(
            source: self.adapterScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        self.installedUserScript = updated
        self.installedTileScriptState = (
            on: self.tileContract != nil && self.tilesAvailable(),
            typesLiteral: self.packagedTileTypesLiteral
        )
        controller.addUserScript(updated)
    }

    /// Tells the page on screen, if it takes part, and any document loaded after it.
    private func publishContinuity() {
        guard !self.isTornDown, let continuity = self.continuity else { return }
        if let controller = self.installedController { self.replaceAdapterScript(in: controller) }
        guard let webView = self.webView, let document = continuity.documentID else { return }
        let script = "window.solstoneDashboardDocument === " + Self.json(document)
            + " && (window.dispatchEvent(new CustomEvent(" + Self.jsString(JournalContinuity.event)
            + ", {detail: Object.freeze(" + Self.json(continuity.state) + ")})), true)"
        webView.evaluateJavaScript(script, in: nil, in: .page) { _ in }
    }

    private func handleContinuity(_ message: [String: Any], document: String) async -> Result<String, Refusal> {
        guard self.continuity != nil, let type = message["type"] as? String, JournalContinuity.types.contains(type)
        else { return .failure(Refusal(message: "unsupported")) }
        let earlier = self.documentCheck
        let check = Task { @MainActor [weak self] in
            _ = await earlier?.value
            guard let self, !self.isTornDown, let webView = self.webView else { return false }
            let script = "window.solstoneDashboardDocument === " + Self.json(document)
            return (try? await webView.evaluateJavaScript(script)) as? Bool == true
        }
        self.documentCheck = check
        guard await check.value, !self.isTornDown,
              let reply = await self.continuity?.receive(message, from: document)
        else { return .failure(Refusal(message: "unavailable")) }
        return .success(Self.json(reply))
    }

    private func setBackState(_ state: JournalBackState, documentID: String?) {
        self.backStateSequence &+= 1
        self.backState = state
        self.backDocumentID = documentID
    }

    /// Forgets any remembered Back state when a new navigation begins or a new document commits
    /// (including back/forward cache restores). Late messages from an older document are rejected.
    func backNavigationStarted() {
        self.backNavigationGeneration &+= 1
        self.setBackState(.none, documentID: nil)
    }

    /// Re-reads the live Back state from the journal's own top document without overwriting any
    /// newer pushed `back.state` message or newer navigation.
    func refreshBackState() {
        guard !self.isTornDown, let contract = self.backContract, let webView = self.webView else { return }
        guard webView.url.flatMap(JournalWebNavigationPolicy.authority(for:)) == self.origin else {
            self.setBackState(.none, documentID: nil)
            return
        }
        let generation = self.backNavigationGeneration
        let sequence = self.backStateSequence
        let originLiteral = Self.jsString(self.originString)
        let readKey = Self.jsString(contract.read)
        let script = """
        (() => {
          try {
            if (window !== window.top || location.origin !== \(originLiteral)) return ['none', null];
            const doc = typeof window.solstoneDashboardDocument === 'string' && window.solstoneDashboardDocument.length > 0
              ? window.solstoneDashboardDocument
              : null;
            if (!doc) return ['none', null];
            const state = window[\(readKey)]?.();
            return [typeof state === 'string' ? state : 'none', doc];
          } catch (_) {
            return ['none', null];
          }
        })()
        """
        webView.evaluateJavaScript(script) { [weak self] value, error in
            guard let self,
                  !self.isTornDown,
                  generation == self.backNavigationGeneration,
                  sequence == self.backStateSequence
            else { return }
            if error == nil,
               let pair = value as? [Any],
               pair.count == 2,
               let rawState = pair[0] as? String,
               let parsed = JournalBackState(rawValue: rawState),
               let doc = pair[1] as? String,
               !doc.isEmpty
            {
                self.setBackState(parsed, documentID: doc)
            } else {
                self.setBackState(.none, documentID: nil)
            }
        }
    }

    /// One-step JS expression required on iPhone: re-checks `layer` and closes it in a single
    /// synchronous evaluation so a layer that vanished while the finger was down can never fall
    /// through to undoing a `link` or stopping a loading `move`. Uses `?.` so pages without the
    /// functions (behind PIN or older journals) answer `false` without throwing.
    static func closeLayerScript(contract: JournalBackContract, origin: String) -> String {
        let originLiteral = Self.jsString(origin)
        let readKey = Self.jsString(contract.read)
        let undoKey = Self.jsString(contract.undo)
        return """
        (() => {
          if (window !== window.top || location.origin !== \(originLiteral)) return [false, 'none'];
          const closed = window[\(readKey)]?.() === 'layer' && window[\(undoKey)]?.() === true;
          const next = window[\(readKey)]?.();
          return [closed, typeof next === 'string' ? next : 'none'];
        })()
        """
    }

    /// Races the single-step close-layer script against `timeout` (default 1 s) without hanging
    /// if the web process is unresponsive.
    func closeOpenLayerIfPresent(timeout: Duration = .seconds(1)) async -> PhoneJournalLayerCloseOutcome {
        guard !Task.isCancelled,
              !self.isTornDown,
              let contract = self.backContract,
              let webView = self.webView,
              webView.url.flatMap(JournalWebNavigationPolicy.authority(for:)) == self.origin
        else { return .timedOutOrUnavailable }
        let generation = self.backNavigationGeneration
        let sequence = self.backStateSequence
        self.backCloseEpoch &+= 1
        let script = Self.closeLayerScript(contract: contract, origin: self.originString)
        let race = LayerCloseRace()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<PhoneJournalLayerCloseOutcome, Never>) in
                guard !Task.isCancelled else {
                    race.finish(.timedOutOrUnavailable)
                    continuation.resume(returning: .timedOutOrUnavailable)
                    return
                }
                guard race.start(continuation: continuation, timeout: timeout) else { return }
                self.evaluateLayerCloseScript(webView, script) { [weak self] value, error in
                    guard !race.isFinished,
                          let self,
                          !self.isTornDown,
                          generation == self.backNavigationGeneration
                    else {
                        race.finish(.timedOutOrUnavailable)
                        return
                    }
                    guard error == nil,
                          let pair = value as? [Any],
                          pair.count == 2,
                          let closed = pair[0] as? Bool
                    else {
                        race.finish(.timedOutOrUnavailable)
                        return
                    }
                    let outcome: PhoneJournalLayerCloseOutcome = closed ? .closedLayer : .alreadyGone
                    guard race.finish(outcome) else { return }
                    self.backCloseEpoch &+= 1
                    if sequence != self.backStateSequence {
                        // A newer `back.state` or refresh already updated state while the script reply
                        // was pending; never revert it with an earlier `parsedNext`, reconcile live.
                        self.refreshBackState()
                        return
                    }
                    let parsedNext = (pair[1] as? String).flatMap(JournalBackState.init(rawValue:)) ?? .none
                    if closed {
                        self.setBackState(parsedNext, documentID: self.backDocumentID)
                    } else {
                        // Layer is gone (or could not be closed); never leave `.layer` stuck so
                        // the next pull or Escape goes home cleanly.
                        self.setBackState(parsedNext == .layer ? .none : parsedNext, documentID: self.backDocumentID)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                race.finish(.timedOutOrUnavailable)
            }
        }
    }

    private func handleBackState(_ message: [String: Any], document: String) async -> Result<String, Refusal> {
        guard let contract = self.backContract,
              self.continuity?.visibility != .retired,
              self.mayAsk(for: contract.state),
              let id = message["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
              let version = message["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.intValue == contract.messageVersion,
              version.doubleValue == Double(contract.messageVersion),
              let rawState = message["state"] as? String,
              let state = JournalBackState(rawValue: rawState)
        else { return .failure(Refusal(message: "unavailable")) }
        let generation = self.backNavigationGeneration
        let closeEpoch = self.backCloseEpoch
        let earlier = self.documentCheck
        let check = Task { @MainActor [weak self] in
            _ = await earlier?.value
            guard let self, !self.isTornDown, let webView = self.webView else { return false }
            let script = "window.solstoneDashboardDocument === " + Self.json(document)
            return (try? await webView.evaluateJavaScript(script)) as? Bool == true
        }
        self.documentCheck = check
        guard await check.value,
              !self.isTornDown,
              self.continuity?.visibility != .retired,
              generation == self.backNavigationGeneration
        else { return .failure(Refusal(message: "unavailable")) }
        if closeEpoch == self.backCloseEpoch {
            self.setBackState(state, documentID: document)
        } else {
            // A layer-close ran while this message was queued behind `documentCheck`; re-read the
            // live page state so an async close message is never silently lost behind `{}`.
            self.refreshBackState()
        }
        return .success("{}")
    }

    @MainActor
    private final class LayerCloseRace {
        private var continuation: CheckedContinuation<PhoneJournalLayerCloseOutcome, Never>?
        private var timeoutTask: Task<Void, Never>?
        private(set) var isFinished = false

        @discardableResult
        func start(
            continuation: CheckedContinuation<PhoneJournalLayerCloseOutcome, Never>,
            timeout: Duration
        ) -> Bool {
            guard !self.isFinished else {
                continuation.resume(returning: .timedOutOrUnavailable)
                return false
            }
            self.continuation = continuation
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.finish(.timedOutOrUnavailable)
            }
            return true
        }

        @discardableResult
        func finish(_ outcome: PhoneJournalLayerCloseOutcome) -> Bool {
            guard !self.isFinished else { return false }
            self.isFinished = true
            self.timeoutTask?.cancel()
            self.timeoutTask = nil
            let continuation = self.continuation
            self.continuation = nil
            continuation?.resume(returning: outcome)
            return true
        }
    }

    func attach(to webView: WKWebView) {
        self.webView = webView
        dashboard?.activeHost = self
        dashboard?.changed = { [weak self] in
            if self?.dashboard?.covered == true {
                self?.webView?.endEditing(true)
                self?.clearPendingDrop()
            }
            self?.updatePanelCover()
            self?.sendDashboardState()
        }
        dashboard?.screenLocked = { [weak self] in
            self?.screenLockPending = true
            self?.sendDashboardState()
        }
        self.ensureDropInteraction()
        self.exportHost?.attachEventEmitter { [weak self, weak webView] detail in
            guard let self, !self.isTornDown, let webView, let exportHost = self.exportHost else { return }
            let eventName = (try? JSONEncoder().encode(exportHost.contract.event))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
            let detailJSON = Self.json(detail)
            let script = "window.dispatchEvent(new CustomEvent(\(eventName),{detail:\(detailJSON)}))"
            webView.evaluateJavaScript(script, in: nil, in: .page) { _ in }
        }
    }

    /// Keeps the host's drop interaction attached to the web view's current content view and
    /// ordered after WebKit's own drop interaction. At initial view creation `WKContentView` has
    /// not installed its own interactions yet, so WebKit later appends its `UIDropInteraction`
    /// after ours and shadows it when both return `true` from `canHandle`. Re-running once the
    /// page is ready keeps ours last while leaving WebKit's intact for non-import drags.
    func ensureDropInteraction() {
        guard !self.isTornDown, self.intake != nil, let webView = self.webView else { return }
        let target = webView.scrollView.subviews.first {
            String(describing: type(of: $0)).contains("WKContentView")
        } ?? webView
        if let existing = self.dropInteraction {
            if self.dropView === target {
                let oursIndex = target.interactions.firstIndex { $0 === existing }
                let lastDropIndex = target.interactions.lastIndex { $0 is UIDropInteraction }
                if let oursIndex, let lastDropIndex, oursIndex == lastDropIndex {
                    return
                }
                target.removeInteraction(existing)
                target.addInteraction(existing)
                return
            }
            self.dropView?.removeInteraction(existing)
        }
        let interaction = UIDropInteraction(delegate: self)
        target.addInteraction(interaction)
        self.dropView = target
        self.dropInteraction = interaction
    }

    func teardown(controller: WKUserContentController?) {
        self.isTornDown = true
        self.endNoteAsset()
        self.backNavigationStarted()
        dismissPanelCover()
        controller?.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .page)
        self.installedController = nil
        self.installedUserScript = nil
        self.installedTileScriptState = nil
        if let interaction = self.dropInteraction {
            self.dropView?.removeInteraction(interaction)
        }
        self.dropView = nil
        self.dropInteraction = nil
        self.clearPendingDrop()
        self.authHost?.tearDown()
        // An export download is app-scoped and keeps going after the journal pane closes.
        self.exportHost?.detachEventEmitter()
        self.finishPicker(nil)
    }

    private func clearPendingDrop() {
        self.pendingDropExpiryTask?.cancel()
        self.pendingDropExpiryTask = nil
        self.pendingDrop?.staging.cancelAndCleanup()
        self.pendingDrop = nil
    }

    func continuityNavigationStarted() {
        self.continuity?.navigationStarted()
    }

    func continuityNavigationFinished() {
        guard let continuity = self.continuity, let webView = self.webView else { return }
        let navigation = continuity.navigation
        webView.evaluateJavaScript("window.solstoneDashboardDocument || ''") { result, _ in
            continuity.navigationEnded(navigation, on: result as? String)
        }
    }

    func dashboardNavigationStarted(fromPage: Bool = false) {
        guard let dashboard, dashboard.activeHost === self else { return }
        let container = self.webView?.superview as? JournalWebContainer
        self.mayShowNoteAsset = fromPage && dashboard.admitted && !dashboard.waitingForPage
            && self.webView?.window != nil && container?.isCovered == false
            && container?.isBehindCover == false && container?.isUnderPage == false
            && self.webView?.url.flatMap(JournalWebNavigationPolicy.authority(for:)) == self.origin
        dashboardSequence += 1
        navigationGeneration += 1
        dashboard.invalidatePrompt()
        dashboard.pinHandoffAcknowledged()
        dashboard.waitingForPage = true
    }

    /// Until commit a failed navigation can still leave the previous file on screen.
    func dashboardDocumentCommitted(noteAsset url: URL?) {
        self.endNoteAsset()
        guard let dashboard, dashboard.activeHost === self else { return }
        // A return to the foreground during a slow navigation may have asked the old
        // document about its lock again. No answer from it can admit the replacement.
        self.dashboardSequence += 1
        dashboard.waitingForPage = true
        guard let url, self.mayShowNoteAsset, dashboard.admitted, JournalWebNavigationPolicy.authority(for: url) == self.origin,
              self.webView?.url == url else { return }
        self.policyDocument = nil
        self.noteAsset = url
    }

    func dashboardNavigationFinished() {
        self.mayShowNoteAsset = false
        guard !self.isTornDown, let dashboard, dashboard.activeHost === self, let webView else { return }
        if let noteAsset {
            guard noteAsset == webView.url, dashboard.admitted else { return }
            self.watchNoteAsset()
            dashboard.waitingForPage = false
            return
        }
        let sequence = dashboardSequence
        let script = "[window.solDashboardLock?.deviceUnlockVersion === 1, window.solstoneDashboardDocument || '']"
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self, !self.isTornDown, dashboard.activeHost === self, sequence == self.dashboardSequence,
                  let info = result as? [Any], info.count == 2 else { return }
            if info[0] as? Bool == false {
                self.policyDocument = nil
                dashboard.waitingForPage = false
            } else if info[1] as? String == self.policyDocument {
                // A cancelled provisional navigation can leave the old document on screen.
                self.sendDashboardState()
            }
        }
    }

    private func endNoteAsset() {
        self.noteAsset = nil
        self.idleTask?.cancel()
        self.idleTask = nil
        if let assetTouch { assetTouch.view?.removeGestureRecognizer(assetTouch) }
        if let assetScroll { assetScroll.view?.removeGestureRecognizer(assetScroll) }
        self.assetTouch = nil
        self.assetScroll = nil
    }

    private func watchNoteAsset() {
        guard let webView, self.noteAsset != nil, self.dashboard?.admitted == true else { return }
        if self.idleTask != nil { return self.checkAssetIdle() }
        if self.assetTouch == nil {
            let touch = TouchDownWatcher { [weak self] _ in self?.assetUsed() }
            webView.addGestureRecognizer(touch)
            self.assetTouch = touch
            // Trackpad and wheel events carry no touches. Leave all gestures to WebKit too.
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(assetUsed))
            scroll.allowedTouchTypes = []
            scroll.allowedScrollTypesMask = .all
            scroll.cancelsTouchesInView = false
            scroll.delegate = self
            webView.addGestureRecognizer(scroll)
            self.assetScroll = scroll
        }
        self.assetIdle.input()
        self.idleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.checkAssetIdle()
            }
        }
    }

    func checkAssetIdle() {
        guard self.noteAsset != nil, let dashboard, dashboard.activeHost === self, dashboard.admitted,
              self.assetIdle.expired(lockRevision: nil, deviceLockOn: dashboard.enabled, policySeconds: dashboard.interval)
        else { return }
        dashboard.revoke()
        WebTileOpener.shared.dashboardLocked(by: dashboard, inScene: self.webView?.sceneID)
    }

    @objc func assetUsed() {
        self.checkAssetIdle()
        guard self.noteAsset != nil, let dashboard, dashboard.admitted, dashboard.activeHost === self,
              !dashboard.waitingForPage else { return }
        self.assetIdle.input()
    }

    /// A UIKit picker or JavaScript alert sits above SwiftUI's journal cover.
    /// Keep the presentation and its continuation alive behind the same unlock action.
    func updatePanelCover() {
        // With a page on top of the journal, what is up belongs to that page.
        guard !isTornDown, let dashboard, dashboard.activeHost === self, dashboard.covered,
              let webView, !webView.isUnderPage, let window = webView.window, let scene = window.windowScene,
              var top = window.rootViewController else {
            dismissPanelCover()
            return
        }
        while let next = top.presentedViewController { top = next }
        guard top is UIAlertController || top is UIDocumentPickerViewController else {
            dismissPanelCover()
            return
        }
        guard panelCover == nil else { return }
        let cover = UIWindow(windowScene: scene)
        cover.windowLevel = .alert + 1
        cover.rootViewController = UIHostingController(rootView: DashboardUnlockPanel(admission: dashboard))
        cover.accessibilityViewIsModal = true
        panelCover = cover
        cover.makeKeyAndVisible()
    }

    private func dismissPanelCover() {
        guard let cover = panelCover else { return }
        let wasKey = cover.isKeyWindow
        cover.isHidden = true
        panelCover = nil
        if wasKey { webView?.window?.makeKey() }
    }

    /// The page's document is gone with its process: same posture as the acknowledgement at navigation start.
    func dashboardProcessTerminated() {
        self.mayShowNoteAsset = false
        self.endNoteAsset()
        self.continuity?.documentEnded()
        self.backNavigationStarted()
        guard let dashboard, dashboard.activeHost === self else { return }
        policyDocument = nil
        dashboard.pinHandoffAcknowledged()
    }

    private func sendDashboardState() {
        guard !isTornDown, let dashboard, dashboard.activeHost === self, let webView else { return }
        if !dashboard.admitted {
            self.mayShowNoteAsset = false
            self.idleTask?.cancel()
            self.idleTask = nil
        }
        if self.noteAsset != nil {
            if dashboard.pinHandoffPending { self.returnForPIN?() }
            else if !dashboard.waitingForPage { self.watchNoteAsset() }
            return
        }
        guard let document = policyDocument else {
            // No current page runs the lock script, so nothing can take the handoff: drop the cover at once.
            dashboard.pinHandoffAcknowledged()
            return
        }
        dashboardSequence += 1
        let sequence = dashboardSequence
        let state: [String: Any] = ["version": 1, "supported": true,
                                    "enabled": dashboard.enabled, "unlocked": dashboard.admitted]
        let pending = screenLockPending
        let screenLock = pending ? "window.solDashboardLock.deviceScreenLocked()," : ""
        let source = "window.solstoneDashboardDocument === " + Self.json(document)
            + " && (" + screenLock + "window.solDashboardLock.deviceState(" + Self.json(state) + "), true)"
        webView.evaluateJavaScript(source) { [weak self] result, _ in
            guard let self, !self.isTornDown, dashboard.activeHost === self, sequence == self.dashboardSequence,
                  self.policyDocument == document else { return }
            guard result as? Bool == true else {
                // Another document is on screen: same posture as the acknowledgement at navigation start.
                // A screen lock stays pending for that document's first policy.
                if result as? Bool == false { dashboard.pinHandoffAcknowledged() }
                return
            }
            if pending { self.screenLockPending = false }
            dashboard.pinHandoffAcknowledged()
            dashboard.waitingForPage = false
        }
    }

    /// The owner used the tile on top of this page, which counts as using the page. Otherwise the
    /// page counts only what it gets itself, locks under the tile, and takes the tile along while
    /// the owner works in it. This never unlocks: a locked page ignores it, and so does one that
    /// has no `deviceActivity`.
    func tileUsed(at now: ContinuousClock.Instant = .now) {
        if self.noteAsset != nil { return self.assetUsed() }
        guard !isTornDown, let dashboard, dashboard.activeHost === self, dashboard.admitted,
              let webView, let document = policyDocument else { return }
        if let lastTileUse, now - lastTileUse < .milliseconds(500) { return }
        lastTileUse = now
        let source = "window.solstoneDashboardDocument === " + Self.json(document)
            + " && void window.solDashboardLock?.deviceActivity?.()"
        webView.evaluateJavaScript(source, in: nil, in: .page) { _ in }
    }

    private func handleDashboard(_ type: String, message: [String: Any], document: String) async -> Result<String, Refusal> {
        guard let dashboard, let webView,
              let id = message["id"] as? String, !id.isEmpty,
              let version = message["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1 else {
            return .failure(Refusal(message: "unavailable"))
        }
        let generation = navigationGeneration
        let script = "window.solstoneDashboardDocument === " + Self.json(document)
        guard (try? await webView.evaluateJavaScript(script)) as? Bool == true,
              !isTornDown, generation == navigationGeneration, dashboard.activeHost === self,
              // The owner may have closed the page since it asked.
              mayAsk(for: type) else { return .failure(Refusal(message: "unavailable")) }
        switch type {
        case "dashboardLock.policy":
            guard let pin = message["pinEnabled"] as? NSNumber, CFGetTypeID(pin) == CFBooleanGetTypeID(),
                  let timeout = message["timeoutSeconds"] as? NSNumber, CFGetTypeID(timeout) != CFBooleanGetTypeID(),
                  [0, 60, 300, 900].contains(timeout.intValue), timeout.doubleValue == Double(timeout.intValue),
                  pin.boolValue || timeout.intValue == 300 else { return .failure(Refusal(message: "invalid policy")) }
            policyDocument = document
            dashboard.applyPolicy(pinEnabled: pin.boolValue, timeoutSeconds: timeout.intValue)
            sendDashboardState()
        case "dashboardLock.openSettings":
            dashboard.settingsPresented = true
        case "dashboardLock.lock":
            dashboard.revoke()
            WebTileOpener.shared.dashboardLocked(by: dashboard, inScene: self.webView?.sceneID)
        default:
            return .failure(Refusal(message: "unsupported"))
        }
        return .success("{}")
    }

    // MARK: - Messages

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        let frame = message.frameInfo
        let security = frame.securityOrigin
        let sender = JournalWebNavigationPolicy.Authority(
            scheme: security.protocol.lowercased(),
            host: security.host.lowercased(),
            port: security.port == 0 ? (security.protocol.lowercased() == "https" ? 443 : 80) : security.port
        )
        let current = message.webView?.url.flatMap(JournalWebNavigationPolicy.authority(for:))
        guard frame.isMainFrame, sender == self.origin, current == self.origin,
              let packet = message.body as? String
        else {
            journalWebLog.notice("import host refused a message outside the journal's top document")
            return (nil, "unavailable")
        }
        switch await self.handle(packet: packet) {
        case .success(let reply):
            return (reply, nil)
        case .failure(let refusal):
            return (nil, refusal.message)
        }
    }

    struct Refusal: Error, Equatable {
        let message: String
    }

    /// A page nobody looks at opens nothing. One nobody has asked for yet may say how it is. One the
    /// owner has closed, or left with the app, may also follow and end what it had begun.
    private func mayAsk(for type: String?) -> Bool {
        var allowed = ["dashboardLock.policy", "host.ready", "notice.selection"]
        if let back = self.backContract { allowed.append(back.state) }
        switch self.continuity?.visibility {
        case .preparing: break
        case .hidden:
            allowed += ["dashboardLock.lock", "host.status", "tile.covered"]
            if let auth = self.authHost?.contract { allowed.append(auth.cancel) }
            if let export = self.exportHost?.contract { allowed += [export.status, export.cancel, export.deviceSpace] }
        case .visible, .retired, nil: return true
        }
        return type.map(allowed.contains) ?? false
    }

    /// The page's packet, `{documentId, message}`, after the frame and origin checks. Returns the
    /// reply as JSON text.
    func handle(packet: String) async -> Result<String, Refusal> {
        guard !self.isTornDown,
              packet.utf8.count <= Self.maxPacketBytes,
              let envelope = (try? JSONSerialization.jsonObject(with: Data(packet.utf8))) as? [String: Any],
              let documentID = envelope["documentId"] as? String,
              UUID(uuidString: documentID) != nil
        else { return .failure(Refusal(message: "unavailable")) }
        guard let message = envelope["message"] as? [String: Any] else {
            return .failure(Refusal(message: "invalid message"))
        }
        if let type = message["type"] as? String, type.hasPrefix("dashboardLock.") {
            guard self.mayAsk(for: type) else { return .failure(Refusal(message: "unavailable")) }
            return await handleDashboard(type, message: message, document: documentID)
        }
        // Before a new document is taken in below, which ends what the old one was doing. An old
        // page's late message must not do that.
        if let type = message["type"] as? String, type.hasPrefix("continuity.") {
            return await self.handleContinuity(message, document: documentID)
        }
        if let type = message["type"] as? String, let back = self.backContract, type == back.state {
            return await self.handleBackState(message, document: documentID)
        }
        guard self.mayAsk(for: message["type"] as? String) else {
            // A page that asks for a sign-in gets the answer it knows for one that isn't opened.
            if self.continuity?.visibility == .hidden, let authHost = self.authHost,
               message["type"] as? String == authHost.contract.authorize {
                return .success(Self.json(authHost.refusal(of: message)))
            }
            return .failure(Refusal(message: "unavailable"))
        }
        if documentID != self.documentID {
            // A new journal document. Anything the old one was waiting on no longer has a page.
            self.documentID = documentID
            self.documentGeneration += 1
            self.pageReady = false
            self.clearPendingDrop()
            self.authHost?.tearDown()
        }
        let type = message["type"] as? String
        switch type {
        case "notice.selection":
            let selection = NoticeRecovery.parseSelection(message["selection"] as? [String: Any])
            let rawVisible = message["visibleId"] as? String
            let visibleID = rawVisible.flatMap { NoticeLiveID.isNotice($0) ? $0 : nil }
            self.onNoticeSelection?(selection, visibleID)
            return .success("{}")
        case "tile.covered":
            // The dashboard covered itself (its PIN lock, on its own timer): an open tile goes
            // too. Anything that sends it can only close a tile.
            if self.tileContract != nil { WebTileOpener.shared.dashboardLocked(by: self.dashboard, inScene: self.webView?.sceneID) }
            return .success("{}")
        case "host.ready":
            self.pageReady = true
            self.ensureDropInteraction()
            // What an earlier page here handed over keeps going, and that page may never have
            // heard so. This one follows the same items by their IDs. Nothing is handed over again.
            return .success(Self.json(["items": self.handedOver]))
        case "host.status":
            guard let intake = self.intake,
                  let item = (message["item"] as? String).flatMap(UUID.init(uuidString:))
            else {
                return .success(Self.json(JournalImportItemState.gone.reply))
            }
            let state = await intake.state(of: item).reply
            if Self.isFinal(state) { self.handedOver.removeAll { $0["item"] == ShareImportStore.itemIDString(item) } }
            return .success(Self.json(state))
        case self.contract.pick:
            guard self.intake != nil,
                  let id = message["id"] as? String, !id.isEmpty, id.utf8.count <= 128
            else {
                var reply: [String: Any] = ["type": self.contract.unsupported]
                if let id = message["id"] as? String { reply["id"] = id }
                return .success(Self.json(reply))
            }
            var reply = await self.pick(message)
            reply["id"] = id
            reply["type"] = self.contract.reply
            return .success(Self.json(reply))
        default:
            if let type, let authHost = self.authHost, authHost.handles(type: type) {
                return .success(Self.json(await authHost.handle(message, type: type)))
            }
            if let type, let exportHost = self.exportHost, exportHost.handles(type: type) {
                return .success(Self.json(await exportHost.handle(message, type: type)))
            }
            if let type, let tiles = self.tileContract, type == tiles.open {
                return .success(Self.json(await self.openTile(message, contract: tiles)))
            }
            var reply: [String: Any] = ["type": self.contract.unsupported]
            if let id = message["id"] as? String { reply["id"] = id }
            return .success(Self.json(reply))
        }
    }

    /// `{type: "tile.open", id, tileId}` → `{type: "tile.result", id, status, reason?}`.
    private func openTile(_ message: [String: Any], contract tiles: JournalTileContract) async -> [String: Any] {
        // Only while the page was told `tile.open` exists; the open flow checks again regardless.
        guard self.tilesAvailable(), let id = message["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
              let tileId = message["tileId"] as? String, WebTileID.isValid(tileId)
        else {
            var reply: [String: Any] = ["type": self.contract.unsupported]
            if let id = message["id"] as? String { reply["id"] = id }
            return reply
        }
        let result = await self.openTileAction(tileId, self.dashboard)
        var reply: [String: Any] = ["type": tiles.result, "id": id, "status": result.status]
        if let reason = result.reason { reply["reason"] = reason }
        return reply
    }

    private func pick(_ message: [String: Any]) async -> [String: Any] {
        guard let intake = self.intake else { return ["outcome": "refused"] }
        guard !self.busy else {
            if let token = message["drop"] as? String, self.pendingDrop?.token == token {
                self.clearPendingDrop()
            }
            return ["outcome": "busy"]
        }
        guard let area = message["area"] as? String, !area.isEmpty, area.utf8.count <= 96,
              let context = message["context"] as? [String: Any],
              let flag = message["multiple"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
              let accept = message["accept"] as? [Any],
              let contextData = try? JSONSerialization.data(withJSONObject: context),
              contextData.count <= self.contract.contextMaxBytes,
              let contextText = String(data: contextData, encoding: .utf8)
        else { return ["outcome": "refused"] }
        self.busy = true
        defer { self.busy = false }
        let handoff = ShareImportHandoff(area: area, context: contextText)
        let generation = self.documentGeneration

        if let token = message["drop"] as? String {
            if self.dashboard?.covered == true {
                self.clearPendingDrop()
                return ["outcome": "refused"]
            }
            guard let drop = self.pendingDrop, drop.token == token else { return ["outcome": "refused"] }
            self.pendingDropExpiryTask?.cancel()
            self.pendingDropExpiryTask = nil
            self.pendingDrop = nil
            defer { drop.staging.cancelAndCleanup() }
            let entries = await drop.staging.waitForEntries()
            var providers: [any ShareItemProvider] = []
            var names: [String] = []
            var preRefused: [JournalImportIntakeResult.Refused] = []
            for entry in entries {
                switch entry {
                case .staged(let url, let name, let contentType):
                    providers.append(PickedFileItemProvider(url: url, fallbackContentType: contentType))
                    names.append(name)
                case .refused(let name, let reason):
                    preRefused.append(.init(name: name, reason: reason))
                }
            }
            var result = providers.isEmpty
                ? JournalImportIntakeResult()
                : await intake.take(providers, names: names, handoff: handoff)
            result.refused.insert(contentsOf: preRefused, at: 0)
            return self.handOver(result, id: message["id"] as? String)
        }

        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: Self.contentTypes(accept: accept.compactMap { $0 as? String }),
            asCopy: true
        )
        picker.allowsMultipleSelection = flag.boolValue
        picker.delegate = self
        let urls: [URL]? = await withCheckedContinuation { continuation in
            self.pickerContinuation = continuation
            if !self.present(picker) {
                self.finishPicker(nil)
            }
        }
        defer {
            // The picker's copies were ours to read; the queue holds its own durable copy now.
            for url in urls ?? [] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        guard let urls, !urls.isEmpty, generation == self.documentGeneration, !self.isTornDown else {
            return ["outcome": "cancelled"]
        }
        let chosen = Array(urls.prefix(Self.maxFiles))
        var result = await intake.take(
            chosen.map { PickedFileItemProvider(url: $0) },
            names: chosen.map(\.lastPathComponent),
            handoff: handoff
        )
        let overLimit = AppStrings.ios_share_toomanyfiles(String(Self.maxFiles))
        for url in urls.dropFirst(Self.maxFiles) {
            result.refused.append(.init(name: url.lastPathComponent, reason: overLimit))
        }
        return self.handOver(result, id: message["id"] as? String)
    }

    /// Notes what the queue took before the page is told, since the page may be gone by then.
    private func handOver(_ result: JournalImportIntakeResult, id: String?) -> [String: Any] {
        for accepted in result.accepted {
            self.handedOver.append([
                "item": ShareImportStore.itemIDString(accepted.item), "name": accepted.name, "id": id ?? "",
            ])
        }
        return Self.reply(for: result)
    }

    /// The page follows an item no further than this.
    private static func isFinal(_ state: [String: Any]) -> Bool {
        switch state["state"] as? String {
        case "delivered", "gone": true
        case "attention": state["review_required"] as? Bool != true
        default: false
        }
    }

    private static func reply(for result: JournalImportIntakeResult) -> [String: Any] {
        [
            "outcome": result.accepted.isEmpty ? "refused" : "queued",
            "items": result.accepted.map { accepted -> [String: Any] in
                var item: [String: Any] = ["item": ShareImportStore.itemIDString(accepted.item), "name": accepted.name]
                if let size = accepted.size { item["size"] = size }
                return item
            },
            "refused": result.refused.map { ["name": $0.name, "reason": $0.reason] },
        ]
    }

    /// The page's filters, as the picker's types: `.txt`, `text/plain` and `image/*` each name a
    /// type. A filter the system has no type for is skipped; none at all offers any file.
    nonisolated static func contentTypes(accept: [String]) -> [UTType] {
        var types: [UTType] = []
        for token in accept.prefix(64) {
            let token = token.trimmingCharacters(in: .whitespaces).lowercased()
            guard !token.isEmpty, token.utf8.count <= 128 else { continue }
            let type: UTType?
            if token.hasPrefix(".") {
                type = UTType(filenameExtension: String(token.dropFirst()))
            } else if token.hasSuffix("/*") {
                switch token {
                case "image/*": type = .image
                case "audio/*": type = .audio
                case "video/*": type = .movie
                case "text/*": type = .text
                default: type = nil
                }
            } else if token.contains("/") {
                type = UTType(mimeType: token)
            } else {
                type = nil
            }
            if let type, !types.contains(type) {
                types.append(type)
            }
        }
        return types.isEmpty ? [.item] : types
    }

    private func present(_ picker: UIViewController) -> Bool {
        if self.presentPicker(picker) { return true }
        guard var top = self.webView?.window?.rootViewController else { return false }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        top.present(picker, animated: true)
        updatePanelCover()
        return true
    }

    /// The view has gone and the page stays. Whatever was open over it has gone too, and may not
    /// have said so.
    func presentationEnded() {
        self.authHost?.tearDown()
        self.finishPicker(nil)
    }

    private func finishPicker(_ urls: [URL]?) {
        guard let continuation = self.pickerContinuation else { return }
        self.pickerContinuation = nil
        continuation.resume(returning: urls)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        self.finishPicker(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        self.finishPicker(nil)
    }

    // MARK: - Drops

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        self.intake != nil && self.pageReady && !self.isTornDown && self.dashboard?.covered != true
            && session.hasItemsConforming(toTypeIdentifiers: [UTType.data.identifier])
            && session.items.contains { item in
                JournalDropStaging.contentType(for: item.itemProvider.registeredTypeIdentifiers) != nil
            }
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
        self.offerDrop(session.items.map(\.itemProvider))
    }

    /// Starts staging dropped items immediately inside `performDrop`, holds them behind a one-time
    /// token, and tells the page, which asks for them with the card the owner dropped on, or as a
    /// general import.
    @discardableResult
    func offerDrop(_ providers: [NSItemProvider]) -> String? {
        guard self.pageReady, !self.isTornDown, self.dashboard?.covered != true,
              !providers.isEmpty, let webView = self.webView
        else { return nil }
        self.clearPendingDrop()
        let token = UUID().uuidString.lowercased()
        let staging = JournalDropStaging.start(providers: providers, token: token, maxFiles: Self.maxFiles)
        self.pendingDrop = (token, staging)
        let lifetime = self.dropLifetime
        self.pendingDropExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled, let self, self.pendingDrop?.token == token else { return }
            self.clearPendingDrop()
        }
        let event = (try? JSONEncoder().encode(self.contract.drop)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        let script = "window.dispatchEvent(new CustomEvent(\(event),{cancelable:true,detail:{token:'\(token)'}}))"
        webView.evaluateJavaScript(script, in: nil, in: .page) { _ in }
        return token
    }

    // MARK: - The page side

    /// Defines the capability in the journal's top document only. It reads each queued item's
    /// progress while the document is open and raises the contract's status event.
    /// `["tile.open"]` whenever the tile contract is packaged; advertised via live `tilesOn`.
    private var packagedTileTypesLiteral: String {
        guard let tiles = self.tileContract,
              let data = try? JSONSerialization.data(withJSONObject: [tiles.open]),
              let text = String(data: data, encoding: .utf8)
        else { return "[]" }
        return text
    }

    private var packagedBackTypesLiteral: String {
        guard let back = self.backContract,
              let data = try? JSONSerialization.data(withJSONObject: [back.state]),
              let text = String(data: data, encoding: .utf8)
        else { return "[]" }
        return text
    }

    var adapterScript: String {
        let origin = Self.jsString(self.originString)
        let authJSON = self.authHost?.contractJSON ?? "null"
        let exportJSON = self.exportHost?.contractJSON ?? "null"
        let tileEventName = Self.jsString(self.tileAvailabilityEventName)
        let initialTilesOn = self.tileContract != nil && self.tilesAvailable()
        return """
        ((contract, origin, auth, exportContract) => {
          if (window !== window.top || location.origin !== origin) return;
          const native = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(Self.handlerName);
          if (!native) return;
          const documentId = crypto.randomUUID();
          const post = async message => JSON.parse(await native.postMessage(JSON.stringify({documentId, message})));
          const authTypes = auth ? [auth.prepare, auth.authorize, auth.cancel] : [];
          const exportTypes = exportContract ? [
            exportContract.start,
            exportContract.status,
            exportContract.pause,
            exportContract.resume,
            exportContract.cancel,
            exportContract.reveal,
            exportContract.deviceSpace
          ] : [];
          const dashboardTypes = \(self.dashboard != nil ? "['dashboardLock.policy','dashboardLock.openSettings','dashboardLock.lock']" : "[]");
          const continuityTypes = \(self.continuity != nil ? Self.json(JournalContinuity.types) : "[]");
          const backTypes = \(self.packagedBackTypesLiteral);
          const continuity = \(self.continuity.map { Self.json($0.state) } ?? "null");
          if (dashboardTypes.length || continuityTypes.length || backTypes.length) Object.defineProperty(window, 'solstoneDashboardDocument', {value:documentId});
          const importTypes = \(self.intake != nil ? "[contract.pick]" : "[]");
          const baseTypes = Object.freeze([...importTypes, ...authTypes, ...exportTypes, ...dashboardTypes, ...continuityTypes, ...backTypes]);
          const tileTypes = \(self.packagedTileTypesLiteral);
          const withTileTypes = Object.freeze([...baseTypes, ...tileTypes]);
          let tilesOn = \(initialTilesOn ? "true" : "false") && tileTypes.length > 0;
          const readVisibleNoticeId = () => {
            try {
              const fn = window.__solstoneVisibleNoticeId;
              return typeof fn === 'function' ? (fn() ?? null) : null;
            } catch (_) { return null; }
          };
          let noticeSelection = window.__solstoneNoticeSelection;
          Object.defineProperty(window, '__solstoneNoticeSelection', {
            configurable: true,
            enumerable: true,
            get() { return noticeSelection; },
            set(value) {
              noticeSelection = value;
              post({type:'notice.selection', selection: value ?? null, visibleId: readVisibleNoticeId()}).catch(() => {});
            }
          });
          if (noticeSelection !== undefined) {
            post({type:'notice.selection', selection: noticeSelection ?? null, visibleId: readVisibleNoticeId()}).catch(() => {});
          }
          const items = {};
          let timer;
          // A page nobody is looking at has no row to keep up to date.
          let isShown = !continuity || continuity.visibility === 'visible';
          const follow = () => {
            if (isShown && !timer && Object.keys(items).length) timer = setTimeout(update, 0);
          };
          const heard = state => {
            if (!state || typeof state.visibility !== 'string') return;
            isShown = state.visibility === 'visible';
            follow();
          };
          if (continuity) window.addEventListener(\(Self.jsString(JournalContinuity.event)), event => heard(event.detail));
          async function update() {
            for (const [item, record] of Object.entries(items)) {
              try {
                const status = await post({type:'host.status', item});
                const serial = JSON.stringify(status);
                if (record.last !== serial) {
                  record.last = serial;
                  window.dispatchEvent(new CustomEvent(contract.event, {detail:{
                    ...status, type:contract.status, item, name:record.name, id:record.id,
                  }}));
                }
                const holdForReview = status.state === 'attention' && status.review_required === true;
                record.reviewWaiting = holdForReview;
                if (['delivered', 'gone'].includes(status.state) || (status.state === 'attention' && !holdForReview)) {
                  delete items[item];
                }
              } catch (_) { /* Read again while the document is open. */ }
            }
            const remaining = Object.values(items);
            if (remaining.length && isShown) {
              const onlyReview = remaining.every(r => r.reviewWaiting);
              timer = setTimeout(update, onlyReview ? 2000 : 400);
            } else {
              timer = undefined;
            }
          }
          if (baseTypes.length || tileTypes.length) {
            const host = {
              version:contract.version,
              get types() { return tilesOn ? withTileTypes : baseTypes; },
              async send(message) {
                if (!message || typeof message.id !== 'string' || typeof message.type !== 'string') throw new TypeError();
                if (tileTypes.includes(message.type)) {
                  if (!tilesOn) return {type:contract.unsupported, id:message.id};
                  return await post(message);
                }
                if (authTypes.includes(message.type) || exportTypes.includes(message.type) || dashboardTypes.includes(message.type) || backTypes.includes(message.type)) return await post(message);
                if (continuityTypes.includes(message.type)) {
                  const reply = await post(message);
                  heard(reply);
                  return reply;
                }
                if (!importTypes.includes(message.type)) return {type:contract.unsupported, id:message.id};
                const reply = await post(message);
                for (const item of reply.items || []) items[item.item] = {id:message.id, name:item.name};
                follow();
                return reply;
              }
            };
            if (continuity) host.continuity = Object.freeze(continuity);
            Object.defineProperty(window, contract.capability, {value:Object.freeze(host)});
          }
          window.addEventListener(\(tileEventName), event => {
            tilesOn = Boolean(event && event.detail && event.detail.on === true) && tileTypes.length > 0;
          });
          // Only a real lock closes a tile: lock now, the device deadline, or another tab's lock.
          // The page covering itself when it's hidden, left or offline isn't one, and doesn't fire this.
          window.addEventListener('sol-dashboard-lock-engaged', () => {
            post({type:'tile.covered'}).catch(() => {});
          });
          if (importTypes.length) {
            window.addEventListener(contract.drop, event => {
              // A card can take the drop as its own. A drop anywhere else is a general import.
              queueMicrotask(() => {
                if (!event.defaultPrevented && event.detail && event.detail.token)
                  window[contract.capability].send({type:contract.pick, id:crypto.randomUUID(), area:'quick',
                    accept:[], multiple:true, context:{}, drop:event.detail.token}).catch(() => {});
              });
            });
          }
          const ready = () => {
            if (window.solstoneImportContract && window.solstoneImportContract.version === contract.version)
              post({type:'host.ready'}).then(reply => {
                for (const item of reply.items || []) items[item.item] ??= {id:item.id, name:item.name};
                follow();
              }).catch(() => {});
          };
          document.addEventListener('DOMContentLoaded', ready, {once:true});
        })(\(self.contractJSON.trimmingCharacters(in: .whitespacesAndNewlines)), \(origin), \(authJSON), \(exportJSON));
        """
    }

    private static func jsString(_ value: String) -> String {
        (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    private static func json(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }
}

extension JournalImportHost: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool { gestureRecognizer === self.assetScroll }
}
