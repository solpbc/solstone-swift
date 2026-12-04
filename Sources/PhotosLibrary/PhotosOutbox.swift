// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// One library photo copy, exported and ready to stage in the send queue.
nonisolated struct PhotosOutboxCopy: Equatable, Sendable {
    var assetID: String
    var cloudID: String?
    var jpeg: Data
    /// The wanted item's capture time, as the journal sent it.
    var capturedAt: String?
}

/// How a library photo copy travels as an ordinary source item on `/app/devices/ingest`.
nonisolated enum PhotosOutboxWire {
    static let capability = "photos_library_ingest"
    static let partID = "photo"
    static let filename = "library_photo.jpg"
    static let contentType = "image/jpeg"
    /// Photos items queued, in flight or in attention, at most. An item the journal refused for
    /// its own envelope, waiting out its pacing in attention, does not count.
    static let depthLimit = 32
    /// A delivery in the foreground asks for more only while the queue is at or below this.
    static let refillDepth = 16
    /// Attention outcomes in a row, with no photos delivery between them, that stop leasing.
    static let breakerThreshold = 3

    /// The send-queue item for an asset: one per asset, so a queued copy is never staged twice.
    static func itemID(assetID: String) -> UUID {
        ScreenshotsWire.itemID(forHash: ScreenshotsWire.sha256Hex(Data("photos-library-asset\u{0}\(assetID)".utf8)))
    }

    /// A capture time later than `now` is taken as `now`.
    static func createdAt(capturedAt: String?, now: Date) -> Date {
        guard let capturedAt, let captured = Self.date(capturedAt) else { return now }
        return min(captured, now)
    }

    static func manifest(
        for copy: PhotosOutboxCopy,
        hash: String,
        now: Date,
        timeZone: TimeZone = .current
    ) -> TransferManifest {
        let created = Self.createdAt(capturedAt: copy.capturedAt, now: now)
        // Advisory only: the journal places the photo by its own record of the capture time.
        let placement = ScreenshotsWire.placement(of: created, timeZone: timeZone)
        return TransferManifest(
            itemID: Self.itemID(assetID: copy.assetID),
            source: PhotosLibraryWire.sourceKey,
            createdAt: created,
            priority: TransferPriorityInputs(basePriority: .low, sourceKey: PhotosLibraryWire.sourceKey),
            payloadParts: [
                TransferPayloadPartDescriptor(
                    partID: Self.partID,
                    kind: .file,
                    relativePath: Self.filename,
                    filename: Self.filename,
                    contentType: Self.contentType,
                    byteCount: copy.jpeg.count,
                    contentHash: hash
                ),
            ],
            endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
            observerIngest: TransferObserverIngestMetadata(
                platform: "ios",
                segment: placement.segment,
                day: placement.day,
                startedAt: created,
                durationS: 1,
                sources: [PhotosLibraryWire.sourceKey],
                ingestProtocolVersion: 3,
                tz: timeZone.identifier,
                utcOffsetSeconds: placement.offsetSeconds,
                photo: TransferPhotoMeta(v: 1, assetID: copy.assetID, cloudID: copy.cloudID)
            ),
            appVersion: AppVersion.shortVersion
        )
    }

    static func assetID(_ manifest: TransferManifest) -> String? {
        manifest.observerIngest?.photo?.assetID
    }

    private static func date(_ value: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: value) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value)
    }
}

/// The send queue as the photos source sees it.
nonisolated protocol PhotosOutbox: Sendable {
    /// Whether the send queue has read its spool, waiting a bounded time for it.
    func awaitSpoolLoaded() async -> Bool
    /// Photos items queued, in flight or in attention, leaving out paced refusals.
    func depth() async -> Int
    /// Whether the send queue holds an item for this asset.
    func holds(assetID: String) async -> Bool
    func stage(_ copy: PhotosOutboxCopy) async throws
    /// What the paired journal said about `photos_library_ingest`, starting one read while unknown.
    func ingestCapability() async -> SourceCapabilityGate.Capability
}

/// Stages library photo copies in the transfer engine's durable queue.
nonisolated final class PhotosTransferOutbox: PhotosOutbox {
    private let engine: TransferEngine
    private let gate: SourceCapabilityGate
    private let stagingURL: URL
    private let endpoint: @Sendable () async -> TransferResolvedEndpoint?
    private let loadTimeout: Duration

    init(
        engine: TransferEngine,
        gate: SourceCapabilityGate,
        stagingURL: URL,
        endpoint: @escaping @Sendable () async -> TransferResolvedEndpoint?,
        loadTimeout: Duration = .seconds(10)
    ) {
        self.engine = engine
        self.gate = gate
        self.stagingURL = stagingURL
        self.endpoint = endpoint
        self.loadTimeout = loadTimeout
    }

    func awaitSpoolLoaded() async -> Bool {
        let deadline = ContinuousClock.now + self.loadTimeout
        while !(await self.engine.isInitializedForLaunch) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    func depth() async -> Int {
        // A settled refusal waits in attention for a day. Counting it would let refusals spread
        // over time fill the window and stop leasing with nothing left to send; a burst of them
        // trips the breaker instead.
        await self.engine.itemSnapshots(sourceKey: PhotosLibraryWire.sourceKey)
            .filter { !($0.state == .attention && $0.refusalPaced) }
            .count
    }

    func holds(assetID: String) async -> Bool {
        await self.engine.itemSnapshot(itemID: PhotosOutboxWire.itemID(assetID: assetID)) != nil
    }

    func stage(_ copy: PhotosOutboxCopy) async throws {
        let stagingURL = self.stagingURL
        let manifest = await Task.detached(priority: .utility) {
            PhotosOutboxWire.manifest(for: copy, hash: ScreenshotsWire.sha256Hex(copy.jpeg), now: Date())
        }.value
        let filename = manifest.itemID.uuidString
        let url = try await Task.detached(priority: .utility) {
            let fileManager = FileManager()
            try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            let destination = stagingURL.appendingPathComponent(filename)
            try copy.jpeg.write(to: destination, options: .atomic)
            return destination
        }.value
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await self.engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: [PhotosOutboxWire.partID: url])
    }

    func ingestCapability() async -> SourceCapabilityGate.Capability {
        guard let endpoint = await self.endpoint() else { return .unknown }
        return await self.gate.capability(at: endpoint)
    }
}
