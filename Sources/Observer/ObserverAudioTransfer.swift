// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL

actor LoopbackTransferEndpointResolver: TransferEndpointResolver {
    private let credentials: PairingCredentialStore
    private let confirmation: JournalSendConfirmationStore
    private var activeLocalPort: Int?
    private var activeConnectionEpoch: UInt64?
    private var admissionGeneration: UInt64 = 0

    init(
        credentials: PairingCredentialStore,
        confirmation: JournalSendConfirmationStore
    ) {
        self.credentials = credentials
        self.confirmation = confirmation
    }

    func update(activeLocalPort: Int?, connectionEpoch: UInt64? = nil) {
        if self.activeLocalPort != activeLocalPort || self.activeConnectionEpoch != connectionEpoch {
            self.admissionGeneration &+= 1
        }
        self.activeLocalPort = activeLocalPort
        self.activeConnectionEpoch = connectionEpoch
    }

    func resolve(_ descriptor: TransferEndpointDescriptor) async -> TransferEndpointResolution {
        guard descriptor.destinationKind == .observerIngest || descriptor.destinationKind == .saveThenStart || descriptor.destinationKind == .glow else {
            return .unavailable(AppStrings.ios_observer_resolve2())
        }
        guard let port = self.activeLocalPort else {
            return .unavailable(AppStrings.ios_observer_stallwaitinglabel())
        }
        let snapshot = self.credentials.snapshot()
        guard let pairing = snapshot.pairing,
              let ownerID = snapshot.deviceOwnerID,
              self.credentials.owns(ownerID: ownerID, pairing: pairing) else {
            return .unavailable("pairing-not-admitted")
        }
        guard self.confirmation.allowsSend(pairing: pairing) else {
            return .unavailable("journal-send-held")
        }
        guard let baseURL = ObserverServerURL.url(localPort: port, path: "/") else {
            return .unavailable(AppStrings.ios_observer_resolve())
        }
        return .available(TransferResolvedEndpoint(
            baseURL: baseURL,
            port: port,
            dispatchOwner: TransferDispatchOwner(
                pairingGeneration: snapshot.pairingGeneration,
                ownerID: ownerID,
                credentialCID: pairing.fingerprint,
                admissionGeneration: self.admissionGeneration,
                journalInstanceID: pairing.instanceID
            )
        ))
    }

    func isCurrent(_ endpoint: TransferResolvedEndpoint) async -> Bool {
        self.currentPairing(for: endpoint) != nil
    }

    func startRequest(
        _ endpoint: TransferResolvedEndpoint,
        start: @Sendable () -> Void
    ) async -> Bool {
        guard let (expected, pairing) = self.currentPairing(for: endpoint) else { return false }
        let credentials = self.credentials
        let confirmation = self.confirmation
        return self.credentials.withCurrentCredentialAdmission(
            ownerID: expected.ownerID,
            pairing: pairing
        ) {
            let snapshot = credentials.snapshot()
            guard snapshot.pairingGeneration == expected.pairingGeneration,
                  snapshot.deviceOwnerID == expected.ownerID,
                  snapshot.pairing?.fingerprint == expected.credentialCID,
                  confirmation.allowsSend(pairing: pairing) else { return nil }
            start()
            return true
        } == true
    }

    private func currentPairing(
        for endpoint: TransferResolvedEndpoint
    ) -> (owner: TransferDispatchOwner, pairing: StoredPairing)? {
        guard let port = endpoint.port,
              port == self.activeLocalPort,
              let expected = endpoint.dispatchOwner,
              expected.admissionGeneration == self.admissionGeneration else { return nil }
        let snapshot = self.credentials.snapshot()
        guard snapshot.pairingGeneration == expected.pairingGeneration,
              snapshot.deviceOwnerID == expected.ownerID,
              let pairing = snapshot.pairing,
              pairing.fingerprint == expected.credentialCID,
              self.credentials.owns(ownerID: expected.ownerID, pairing: pairing),
              self.confirmation.allowsSend(pairing: pairing) else { return nil }
        return (expected, pairing)
    }
}

nonisolated enum ObserverAudioTransferError: Error, Equatable, Sendable {
    case missingSessionID
}

nonisolated enum ObserverAudioTransferDiagnostics {
    static func makeSink(diagnosticLog: DiagnosticLog) -> TransferDiagnosticSink {
        { event in
            Task { @MainActor in
                diagnosticLog.append(
                    category: .upload,
                    severity: Self.severity(for: event.outcome),
                    message: Self.message(for: event.outcome),
                    detail: Self.detail(for: event)
                )
            }
        }
    }

    private static func severity(for outcome: TransferDiagnosticOutcomeSummary) -> DiagnosticSeverity {
        switch outcome {
        case .needsAttention, .hookFailed, .salvaged:
            return .warning
        case .queued, .delivered, .retrying, .held, .dropped, .paused, .resumed:
            return .info
        }
    }

    private static func message(for outcome: TransferDiagnosticOutcomeSummary) -> String {
        switch outcome {
        case .delivered:
            return AppStrings.ios_observer_message4()
        case .needsAttention, .hookFailed, .salvaged:
            return AppStrings.ios_transfer_needsattention()
        case .queued, .retrying, .held, .dropped, .paused, .resumed:
            return AppStrings.ios_observer_stallwaitinglabel()
        }
    }

    private static func detail(for event: TransferDiagnosticEvent) -> String {
        var parts = [
            "source=\(event.source)",
            "item=\(event.itemID.uuidString)",
            "from=\(event.previousState.rawValue)",
            "to=\(event.nextState.rawValue)",
            "attempt=\(event.attempt)",
        ]
        if let elapsed = event.elapsedSinceFirstAttempt,
           let elapsedMs = Int(exactly: (elapsed * 1_000).rounded(.towardZero)) {
            parts.append("elapsedSinceFirstAttemptMs=\(elapsedMs)")
        }
        parts.append("detail=\(event.shortDetail)")
        return parts.joined(separator: " ")
    }
}

@MainActor
final class ObserverAudioTransferEnqueuer {
    private let engine: TransferEngine

    init(engine: TransferEngine) {
        self.engine = engine
    }

    @discardableResult
    func enqueueWatchSegment(
        manifest watchManifest: WatchSegmentManifest,
        audioData: Data?,
        locationData: Data?
    ) async throws -> UUID {
        let manifest = Self.makeWatchManifest(
            watchManifest: watchManifest,
            hasAudio: audioData != nil,
            hasLocation: locationData != nil
        )
        var payloads: [String: Data] = [:]
        if let audioData {
            payloads["audio"] = audioData
        }
        if let locationData {
            payloads["location"] = locationData
        }
        return try await self.engine.enqueue(manifest: manifest, payloads: payloads)
    }

    @discardableResult
    func enqueueWatchChunkMovingFiles(
        audioURL: URL,
        locationURL: URL?,
        sidecar: ChunkSidecar
    ) async throws -> UUID {
        let manifest = Self.makeWatchManifest(
            sidecar: sidecar,
            hasLocation: locationURL != nil
        )
        var payloadFileURLs: [String: URL] = ["audio": audioURL]
        if let locationURL {
            payloadFileURLs["location"] = locationURL
        }
        return try await self.engine.enqueue(manifest: manifest, payloadFileURLs: payloadFileURLs)
    }

    nonisolated static func mapWatchSegmentPowerForWire(
        watchManifest: WatchSegmentManifest
    ) -> (batteryLevel: Double?, batteryState: String?, lowPowerMode: Bool?, powerSampledAt: Date?) {
        let batteryState: String?
        if let state = watchManifest.batteryState, state != WatchBatteryStateReading.unknown.rawValue {
            batteryState = state
        } else {
            batteryState = nil
        }
        return (
            batteryLevel: watchManifest.batteryLevel,
            batteryState: batteryState,
            lowPowerMode: watchManifest.lowPowerMode,
            powerSampledAt: watchManifest.powerSampledAt
        )
    }

    nonisolated static func makeWatchManifest(
        itemID: UUID = UUID(),
        watchManifest: WatchSegmentManifest,
        hasAudio: Bool,
        hasLocation: Bool
    ) -> TransferManifest {
        var sources: [String] = []
        var parts: [TransferPayloadPartDescriptor] = []
        if hasAudio {
            sources.append("audio")
            parts.append(Self.audioPart())
        }
        if hasLocation {
            sources.append("location")
            parts.append(Self.locationPart())
        }
        let power = self.mapWatchSegmentPowerForWire(watchManifest: watchManifest)
        return self.makeManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.watch,
            platform: "watchos",
            createdAt: watchManifest.startedAt,
            segment: watchManifest.segment,
            day: watchManifest.day,
            startedAt: watchManifest.startedAt,
            durationS: watchManifest.duration,
            sources: sources,
            chunkIndex: 0,
            sessionID: watchManifest.id,
            modeRawValue: ObserverMode.meeting.rawValue,
            segmentID: watchManifest.id,
            batteryLevel: power.batteryLevel,
            batteryState: power.batteryState,
            lowPowerMode: power.lowPowerMode,
            powerSampledAt: power.powerSampledAt,
            payloadParts: parts,
            tz: watchManifest.tz,
            utcOffsetSeconds: watchManifest.utcOffsetSeconds
        )
    }

    nonisolated static func makeWatchManifest(
        itemID: UUID = UUID(),
        sidecar: ChunkSidecar,
        hasLocation: Bool
    ) -> TransferManifest {
        var sources = ["audio"]
        var parts = [Self.audioPart()]
        if hasLocation {
            sources.append("location")
            parts.append(Self.locationPart())
        }
        return self.makeManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.watch,
            platform: "watchos",
            createdAt: sidecar.startedAt,
            segment: sidecar.segment,
            day: sidecar.day,
            startedAt: sidecar.startedAt,
            durationS: sidecar.durationS,
            sources: sources,
            chunkIndex: sidecar.chunkIndex,
            sessionID: sidecar.sessionID,
            modeRawValue: sidecar.mode.rawValue,
            segmentID: sidecar.sessionID,
            payloadParts: parts
        )
    }

    nonisolated static func makeMobileSegmentManifest(
        itemID: UUID = UUID(),
        manifest mobileManifest: MobileSegmentManifest,
        now: Date,
        sources: [MobileSegmentSource],
        payloadParts: [TransferPayloadPartDescriptor],
        timeZone: TimeZone = .current
    ) -> TransferManifest {
        let durationS = mobileManifest.durationS
            ?? max(0, (mobileManifest.endedAt ?? now).timeIntervalSince(mobileManifest.startedAt))

        let day: String
        let segment: String
        let tz: String?
        let utcOffsetSeconds: Int?

        if let storedDay = mobileManifest.day, let storedSegment = mobileManifest.segment {
            day = storedDay
            segment = storedSegment
            tz = mobileManifest.tz
            utcOffsetSeconds = mobileManifest.utcOffsetSeconds
        } else {
            day = mobileManifest.day ?? ObserverSegmentNaming.dayString(for: mobileManifest.startedAt, timeZone: timeZone)
            segment = mobileManifest.segment
                ?? ChunkSidecar.segmentString(
                    for: mobileManifest.startedAt,
                    durationSeconds: mobileManifest.durationS ?? 0,
                    timeZone: timeZone
                )
            if let storedOffset = mobileManifest.utcOffsetSeconds {
                tz = mobileManifest.tz
                utcOffsetSeconds = storedOffset
            } else {
                let stamp = SegmentTimeZoneStamp(timeZone: timeZone, startedAt: mobileManifest.startedAt)
                tz = stamp.tz
                utcOffsetSeconds = stamp.utcOffsetSeconds
            }
        }

        return self.makeManifest(
            itemID: itemID,
            source: ObserverAudioTransferSource.mobileSegment,
            platform: "ios",
            createdAt: mobileManifest.startedAt,
            segment: segment,
            day: day,
            startedAt: mobileManifest.startedAt,
            durationS: durationS,
            sources: sources.map(\.rawValue),
            chunkIndex: nil,
            sessionID: nil,
            modeRawValue: mobileManifest.audio.mode?.rawValue,
            segmentID: mobileManifest.segmentID,
            payloadParts: payloadParts,
            tz: tz,
            utcOffsetSeconds: utcOffsetSeconds
        )
    }

    nonisolated static func makeManifest(
        itemID: UUID,
        source: String,
        platform: String,
        createdAt: Date,
        segment: String,
        day: String,
        startedAt: Date,
        durationS: TimeInterval,
        sources: [String],
        chunkIndex: Int?,
        sessionID: UUID?,
        modeRawValue: String?,
        segmentID: UUID?,
        batteryLevel: Double? = nil,
        batteryState: String? = nil,
        lowPowerMode: Bool? = nil,
        powerSampledAt: Date? = nil,
        payloadParts: [TransferPayloadPartDescriptor],
        tz: String? = nil,
        utcOffsetSeconds: Int? = nil
    ) -> TransferManifest {
        TransferManifest(
            itemID: itemID,
            source: source,
            createdAt: createdAt,
            priority: TransferPriorityInputs(basePriority: .normal, sourceKey: source),
            payloadParts: payloadParts,
            endpoint: TransferEndpointDescriptor(
                destinationKind: .observerIngest,
                path: "/app/devices/ingest"
            ),
            observerIngest: TransferObserverIngestMetadata(
                platform: platform,
                segment: segment,
                day: day,
                startedAt: startedAt,
                durationS: durationS,
                sources: sources,
                chunkIndex: chunkIndex,
                sessionID: sessionID,
                modeRawValue: modeRawValue,
                segmentID: segmentID,
                batteryLevel: batteryLevel,
                batteryState: batteryState,
                lowPowerMode: lowPowerMode,
                powerSampledAt: powerSampledAt,
                ingestProtocolVersion: 3,
                tz: tz,
                utcOffsetSeconds: utcOffsetSeconds
            ),
            meta: .object(["source": .string(source)]),
            appVersion: AppVersion.shortVersion
        )
    }

    nonisolated static func mapGarminCommitError(_ error: Error) -> GarminCommitOutcome {
        if case TransferEnqueueIfAbsentError.unverifiedOwnership(.conflict(let reason)) = error {
            switch reason {
            case .payloadMismatch, .manifestMismatch:
                return .conflict
            case .ownerConflict, .manifestUndecodable, .payloadUnreadable:
                break
            }
        }
        return .failed(String(describing: error))
    }

    @discardableResult
    func enqueueGarminWatchSegment(
        _ segment: GarminCommittedSegment
    ) async throws -> TransferEnqueueIfAbsentOutcome {
        let manifest = Self.makeGarminWatchManifest(segment)
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("garmin-ingest-stage", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        let tempAudioURL = stagingDir.appendingPathComponent("\(segment.itemID.uuidString).ogg", isDirectory: false)
        try segment.audioData.write(to: tempAudioURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }
        return try await self.engine.enqueueIfAbsent(
            manifest: manifest,
            equivalentObserverSegmentID: segment.itemID,
            payloadFileURLs: ["audio": tempAudioURL]
        )
    }

    nonisolated static func makeGarminWatchManifest(
        _ segment: GarminCommittedSegment
    ) -> TransferManifest {
        self.makeManifest(
            itemID: segment.itemID,
            source: ObserverAudioTransferSource.watch,
            platform: "garmin",
            createdAt: segment.startedAt,
            segment: segment.segment,
            day: segment.day,
            startedAt: segment.startedAt,
            durationS: TimeInterval(segment.durationSeconds),
            sources: ["audio"],
            chunkIndex: 0,
            sessionID: segment.itemID,
            modeRawValue: ObserverMode.meeting.rawValue,
            segmentID: segment.itemID,
            payloadParts: [Self.audioOggPart()],
            tz: segment.zoneId,
            utcOffsetSeconds: segment.utcOffsetSeconds
        )
    }

    nonisolated static func audioPart() -> TransferPayloadPartDescriptor {
        TransferPayloadPartDescriptor(
            partID: "audio",
            kind: .audio,
            relativePath: "audio.m4a",
            filename: "audio.m4a",
            contentType: "audio/mp4"
        )
    }

    nonisolated static func audioOggPart() -> TransferPayloadPartDescriptor {
        TransferPayloadPartDescriptor(
            partID: "audio",
            kind: .audio,
            relativePath: GarminSlv3Protocol.audioFileName,
            filename: GarminSlv3Protocol.audioFileName,
            contentType: GarminSlv3Protocol.audioContentType
        )
    }

    nonisolated static func locationPart() -> TransferPayloadPartDescriptor {
        TransferPayloadPartDescriptor(
            partID: "location",
            kind: .location,
            relativePath: "location.jsonl",
            filename: "location.jsonl",
            contentType: "application/x-ndjson"
        )
    }

    nonisolated static func screencastPart() -> TransferPayloadPartDescriptor {
        TransferPayloadPartDescriptor(
            partID: "screencast",
            kind: .screen,
            relativePath: "screen.mp4",
            filename: "screen.mp4",
            contentType: "video/mp4"
        )
    }
}

nonisolated enum ObserverAudioTransferSnapshotMapper {
    static func mobileSegmentSourceResults(
        snapshots: [TransferItemSnapshot],
        engine: TransferEngine
    ) async -> [MobileSegmentSource: OnThisPhoneSourceResult] {
        let items = await self.mobileSegmentItems(snapshots: snapshots, engine: engine)
        return Dictionary(uniqueKeysWithValues: MobileSegmentSource.allCases.map { source in
            let kind = OnThisPhoneSourceKind(mobileSegmentSource: source)
            return (source, .loaded(items: OnThisPhoneItemSort.newestFirst(items.filter { $0.sourceKind == kind })))
        })
    }

    static func sourceResult(
        snapshots: [TransferItemSnapshot],
        source: OnThisPhoneAudioSource,
        engine: TransferEngine
    ) async -> OnThisPhoneSourceResult {
        let items = await self.items(snapshots: snapshots, source: source, engine: engine)
        return .loaded(items: OnThisPhoneItemSort.newestFirst(items))
    }

    static func items(
        snapshots: [TransferItemSnapshot],
        source: OnThisPhoneAudioSource,
        engine: TransferEngine
    ) async -> [OnThisPhoneItem] {
        var items: [OnThisPhoneItem] = []
        for snapshot in snapshots {
            let manifest = snapshot.manifest
            let ingest = manifest.observerIngest
            let audioPart = manifest.payloadParts.first { $0.kind == .audio }
            let primaryPart = audioPart ?? manifest.payloadParts.first
            let rawURL: URL?
            if let audioPart {
                rawURL = await engine.payloadFileURL(itemID: snapshot.itemID, partID: audioPart.partID)
            } else {
                rawURL = nil
            }
            let attention = manifest.attention
            let failureReason = attention.map(\.ownerFailureReason)
            items.append(OnThisPhoneItem(
                id: OnThisPhoneItemID.transferIDString(itemID: snapshot.itemID, source: source),
                sourceKind: .audio,
                sendState: self.sendState(for: snapshot.state),
                contentType: primaryPart?.contentType,
                filename: primaryPart?.filename,
                bytes: self.byteCount(manifest.payloadParts),
                originApp: nil,
                basis: nil,
                itemTime: ingest?.startedAt ?? manifest.createdAt,
                targetJournal: nil,
                stream: nil,
                day: ingest?.day,
                segment: ingest?.segment,
                deliveredAt: nil,
                rawFileURL: rawURL,
                audioDurationS: ingest?.durationS,
                failureReason: failureReason,
                failureAttemptCount: snapshot.attempts > 0 ? snapshot.attempts : nil,
                sourceLabel: source.sourceLabel,
                retryAvailable: snapshot.state == .attention,
                lastAttemptAt: attention?.movedAt,
                refusalPaced: snapshot.refusalPaced,
                waitingOnJournal: attention?.isWaitingOnJournal ?? false
            ))
        }
        return items
    }

    static func mobileSegmentItems(
        snapshots: [TransferItemSnapshot],
        engine: TransferEngine
    ) async -> [OnThisPhoneItem] {
        var items: [OnThisPhoneItem] = []
        for snapshot in snapshots {
            let manifest = snapshot.manifest
            let ingest = manifest.observerIngest
            let attention = manifest.attention
            let failureReason = attention.map(\.ownerFailureReason)
            for part in manifest.payloadParts {
                guard let source = MobileSegmentSource(payloadKind: part.kind),
                      let facet = OnThisPhoneMobileSegmentFacet(rawValue: source.rawValue)
                else {
                    continue
                }
                let rawURL = await engine.payloadFileURL(itemID: snapshot.itemID, partID: part.partID)
                items.append(OnThisPhoneItem(
                    id: OnThisPhoneItemID.mobileSegmentTransferIDString(itemID: snapshot.itemID, facet: facet),
                    dropGroupID: OnThisPhoneItemID.mobileSegmentTransferDropGroupID(itemID: snapshot.itemID),
                    sourceKind: OnThisPhoneSourceKind(mobileSegmentSource: source),
                    sendState: self.sendState(for: snapshot.state),
                    contentType: part.contentType,
                    filename: part.filename,
                    bytes: part.byteCount.map(Int64.init),
                    originApp: nil,
                    basis: nil,
                    itemTime: ingest?.startedAt ?? manifest.createdAt,
                    targetJournal: nil,
                    stream: nil,
                    day: ingest?.day,
                    segment: ingest?.segment,
                    deliveredAt: nil,
                    rawFileURL: rawURL,
                    audioDurationS: source == .audio ? ingest?.durationS : nil,
                    locationFixCount: nil,
                    failureReason: failureReason,
                    failureAttemptCount: snapshot.attempts > 0 ? snapshot.attempts : nil,
                    sourceLabel: nil,
                    retryAvailable: snapshot.state == .attention,
                    lastAttemptAt: attention?.movedAt,
                    refusalPaced: snapshot.refusalPaced,
                    waitingOnJournal: attention?.isWaitingOnJournal ?? false
                ))
            }
        }
        return items
    }

    private static func sendState(for state: TransferRuntimeState) -> OnThisPhoneSendState {
        switch state {
        case .queued, .held, .paused, .salvaged:
            return .savedOnThisPhone
        case .dispatching:
            return .sending
        case .attention:
            return .needsAttention
        case .delivered:
            return .inYourJournal
        case .dropped, .staged:
            return .savedOnThisPhone
        }
    }

    private static func byteCount(_ parts: [TransferPayloadPartDescriptor]) -> Int64? {
        let values = parts.reduce(into: [Int]()) { result, part in
            if let byteCount = part.byteCount {
                result.append(byteCount)
            }
        }
        guard !values.isEmpty else { return nil }
        return Int64(values.reduce(0, +))
    }
}

extension MobileSegmentSource {
    nonisolated init?(payloadKind: TransferPayloadKind) {
        switch payloadKind {
        case .audio:
            self = .audio
        case .location:
            self = .location
        case .screen:
            self = .screencast
        case .file, .text:
            return nil
        }
    }
}

private extension OnThisPhoneSourceKind {
    nonisolated init(mobileSegmentSource: MobileSegmentSource) {
        switch mobileSegmentSource {
        case .audio:
            self = .audio
        case .location:
            self = .location
        case .screencast:
            self = .screencast
        }
    }
}
