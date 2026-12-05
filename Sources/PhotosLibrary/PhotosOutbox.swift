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

/// What the send queue has done, read once per round of a background grant.
nonisolated struct PhotosSendProgress: Equatable, Sendable {
    /// Items of every source the queue has delivered or dropped since launch. Only ever rises.
    var settled: Int
    /// Items of every source being sent now.
    var inFlight: Int
    /// Photos items queued, in flight or in attention, leaving out paced refusals (`depth()`).
    var photosWaiting: Int
    var endpointHeld: Bool
    /// Seconds until the soonest retry of any source, on the queue's own clock. `nil` when none.
    var retryDueIn: TimeInterval?
    /// The queue has read its spool but this launch has not let it send yet: a cold launch is
    /// still settling what the last one left.
    var queueStarting = false
}

/// What one round of a background grant's wait on the send queue found.
nonisolated enum PhotosGrantRound: Equatable, Sendable {
    /// No photos are waiting and nothing is being sent.
    case photosSent
    /// Something settled, or something is being sent and has not run past its grace.
    case progress
    /// Nothing moved, but a retry is due soon on an endpoint the queue can use.
    case waitingOnRetry
    /// Nothing moved because the queue has not started sending yet this launch.
    case queueStarting
    case stall
}

/// Decides one round of a grant's wait. Progress is counted by what the queue settles, never by
/// a total against a baseline, so a refill or another source's new items never read as a stall.
nonisolated func evaluateGrantRound(
    previousSettled: Int,
    progress: PhotosSendProgress,
    secondsSinceSettle: TimeInterval,
    retryHorizon: TimeInterval,
    inFlightGrace: TimeInterval
) -> PhotosGrantRound {
    if progress.photosWaiting == 0 && progress.inFlight == 0 { return .photosSent }
    if progress.settled > previousSettled { return .progress }
    if progress.inFlight > 0 && secondsSinceSettle < inFlightGrace { return .progress }
    // Bounded by the same grace, so a launch that never starts sending does not hold the grant.
    if progress.queueStarting && secondsSinceSettle < inFlightGrace { return .queueStarting }
    // An overdue retry that a kick did not start is not about to move.
    if !progress.endpointHeld, let due = progress.retryDueIn, due > 0, due <= retryHorizon {
        return .waitingOnRetry
    }
    return .stall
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
    /// Asks the send queue to look for work now.
    func kick() async
    func sendProgress() async -> PhotosSendProgress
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
}
