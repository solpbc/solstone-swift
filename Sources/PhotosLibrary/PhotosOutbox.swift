// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import SolstonePhotosCore

nonisolated private let photosOutboxLog = Logger(subsystem: "app.solstone.swift", category: "photos")

nonisolated extension SourceCapabilityGate.Capability {
    var photosIngestCapability: PhotosIngestCapability {
        switch self {
        case .unknown: .unknown
        case .listed: .listed
        case .notListed: .notListed
        }
    }
}

nonisolated extension TransferSuccessKind {
    var photosDeliveryOutcome: PhotosOutboxDeliveryOutcome {
        switch self {
        case .removedInJournal: .removedInJournal
        case .delivered, .alreadyStartedOrComplete: .delivered
        }
    }
}

nonisolated extension PhotosOutboxWire {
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
                photo: TransferPhotoMeta(
                    v: 1,
                    assetID: copy.assetID,
                    cloudID: copy.cloudID,
                    senderOriginalSHA256: copy.senderOriginalSHA256
                )
            ),
            appVersion: AppVersion.shortVersion
        )
    }

    static func assetID(_ manifest: TransferManifest) -> String? {
        manifest.observerIngest?.photo?.assetID
    }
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
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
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

    func refusedItemIDs() async -> Set<UUID> {
        let items = await self.engine.itemSnapshots(sourceKey: PhotosLibraryWire.sourceKey)
        return Set(items.filter { $0.state == .attention && $0.refusalPaced }.map(\.itemID))
    }

    func holds(assetID: String) async -> Bool {
        await self.engine.itemSnapshot(itemID: PhotosOutboxWire.itemID(assetID: assetID)) != nil
    }

    func stage(_ copy: PhotosOutboxCopy) async throws {
        let stagingURL = self.stagingURL
        let manifest = await Task.detached(priority: .utility) {
            PhotosOutboxWire.manifest(for: copy, hash: PhotosHashing.sha256Hex(copy.jpeg), now: Date())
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

    func ingestCapability() async -> PhotosIngestCapability {
        guard let endpoint = await self.endpoint() else { return .unknown }
        return await self.gate.capability(at: endpoint).photosIngestCapability
    }

    func kick() async {
        await self.engine.kick()
    }

    func sendProgress() async -> PhotosSendProgress {
        let snapshot = await self.engine.snapshot()
        let waiting = await self.depth()
        let starting = !(await self.engine.isDispatchEnabled)
        return PhotosSendProgress(
            settled: snapshot.counters.deliveredCount + snapshot.counters.droppedCount,
            inFlight: snapshot.counters.inFlightCount,
            photosWaiting: waiting,
            endpointHeld: snapshot.endpointHeld,
            retryDueIn: snapshot.soonestNextAttemptAt.map { $0.timeIntervalSince(snapshot.lastUpdatedAt) },
            queueStarting: starting
        )
    }

    func clearQueued() async {
        if !(await self.awaitSpoolLoaded()) {
            // Clearing a queue that isn't loaded clears nothing. This only reads it; sending waits for launch to finish.
            do {
                try await self.engine.initialize()
            } catch {
                photosOutboxLog.error("queued photos not cleared, the queue can't be read: \(String(describing: error), privacy: .public)")
            }
        }
        await self.engine.dropAll(sourceKey: PhotosLibraryWire.sourceKey)
    }
}
