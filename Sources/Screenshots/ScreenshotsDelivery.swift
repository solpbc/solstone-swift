// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum ScreenshotsTransfer {
    static let partID = "screenshot"

    static func manifest(for upload: ScreenshotsUpload) -> TransferManifest {
        TransferManifest(
            itemID: upload.itemID,
            source: ScreenshotsWire.sourceKey,
            createdAt: upload.created,
            priority: TransferPriorityInputs(basePriority: .low, sourceKey: ScreenshotsWire.sourceKey),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: Self.partID,
                    kind: .file,
                    relativePath: upload.filename,
                    filename: upload.filename,
                    contentType: upload.contentType,
                    byteCount: upload.bytes.count,
                    contentHash: upload.hash
                ),
            ],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
            observerIngest: TransferObserverIngestMetadata(
                platform: "ios",
                segment: upload.segment,
                day: upload.day,
                startedAt: upload.created,
                durationS: 1,
                sources: [ScreenshotsWire.sourceKey],
                ingestProtocolVersion: 3,
                tz: upload.timeZoneIdentifier,
                utcOffsetSeconds: upload.offsetSeconds,
                screenshot: TransferScreenshotMeta(
                    v: 1,
                    capturedAt: upload.capturedAt,
                    takenFrom: "platform"
                )
            ),
            meta: .object([
                "local_id": .string(upload.localIdentifier),
                "sha256": .string(upload.hash),
            ]),
            appVersion: AppVersion.shortVersion
        )
    }

    static func localIdentifier(_ manifest: TransferManifest) -> String? {
        guard case .object(let fields) = manifest.meta, case .string(let value) = fields["local_id"] else { return nil }
        return value
    }

    static func hash(_ manifest: TransferManifest) -> String? {
        guard case .object(let fields) = manifest.meta, case .string(let value) = fields["sha256"] else { return nil }
        return value
    }
}

@MainActor
final class ScreenshotsTransferDelivery: ScreenshotsSending {
    private let engine: TransferEngine
    private let stagingURL: URL
    private let fileManager: FileManager

    init(engine: TransferEngine, stagingURL: URL, fileManager: FileManager = .default) {
        self.engine = engine
        self.stagingURL = stagingURL
        self.fileManager = fileManager
    }

    func send(_ upload: ScreenshotsUpload) async throws {
        let stagingURL = self.stagingURL
        let bytes = upload.bytes
        let filename = upload.itemID.uuidString
        let url = try await Task.detached(priority: .utility) {
            let fileManager = FileManager()
            try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            let destination = stagingURL.appendingPathComponent(filename)
            try bytes.write(to: destination, options: .atomic)
            return destination
        }.value
        defer { try? self.fileManager.removeItem(at: url) }
        _ = try await self.engine.enqueueIfAbsent(
            manifest: ScreenshotsTransfer.manifest(for: upload),
            payloadFileURLs: [ScreenshotsTransfer.partID: url]
        )
    }

    func drop(itemID: UUID) async {
        await self.engine.drop(itemID: itemID)
    }
}
