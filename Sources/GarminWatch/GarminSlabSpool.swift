// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated struct GarminCommittedSegment: Equatable, Sendable {
    let itemID: UUID
    let deviceKey: String
    let segId: Int
    let day: String
    let segment: String
    let startedAt: Date
    let durationSeconds: Int
    let zoneId: String
    let utcOffsetSeconds: Int
    let isPartial: Bool
    let audioData: Data
}

nonisolated enum GarminCommitOutcome: Equatable, Sendable {
    case committed
    case duplicate
    case failed(String)
}

/// Durable, crash-safe phone-side SLV3 slab spool and segment assembler.
///
/// Invariants:
/// - Every valid slab is written atomically before any cumulative ACK advances.
/// - A segment's closing slab is never acknowledged until `commitSegment` confirms durable phone custody.
/// - Duplicate retransmissions are idempotent; out-of-order slabs are held without skipping gaps.
/// - Unsealed segments superseded by a newer `segId` (watch reboot/crash) are recovered as partial
///   segments stamped with their actual elapsed duration rather than dropped or marked 300s.
/// - All files use `.completeFileProtectionUntilFirstUserAuthentication` so BLE background relaunches
///   after an iPhone restart (after first unlock) can spool and commit seamlessly.
actor GarminSlabSpool {
    nonisolated struct SlabAction: Equatable, Sendable {
        let ackSeq: Int64
        let shouldAck: Bool
        let isBgOrigin: Bool
        let isMorePending: Bool
        let watchProtoVer: Int
        let segmentsCommitted: Int
        let rejectedReason: String?
        let queueDrained: Bool
    }

    private struct DeviceState: Codable {
        var contiguousAckSeq: Int64 = -1
        var committedSegmentIDs: [String] = []
    }

    private enum SegmentCommitStatus {
        case committed
        case skipped
        case failed
    }

    private static let maxRememberedCommittedIDs = 512

    private let rootURL: URL
    private let referenceTimeZone: @Sendable () -> TimeZone
    private let commitSegment: @Sendable (GarminCommittedSegment) async -> GarminCommitOutcome

    init(
        rootURL: URL,
        referenceTimeZone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent },
        commitSegment: @escaping @Sendable (GarminCommittedSegment) async -> GarminCommitOutcome
    ) {
        self.rootURL = rootURL
        self.referenceTimeZone = referenceTimeZone
        self.commitSegment = commitSegment
    }

    nonisolated static func defaultRootURL() -> URL {
        if let appGroup = try? AppGroupContainer.rootURL() {
            return appGroup.appendingPathComponent("garmin_slabs", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("garmin_slabs", isDirectory: true)
    }

    func onSlab(deviceKey: String, rawSlab: Data) async -> SlabAction {
        guard let parsed = GarminSlv3Protocol.parseSlv3(rawSlab) else {
            return SlabAction(
                ackSeq: -1,
                shouldAck: false,
                isBgOrigin: false,
                isMorePending: false,
                watchProtoVer: -1,
                segmentsCommitted: 0,
                rejectedReason: "not_slv3",
                queueDrained: false
            )
        }
        guard parsed.tagOk else {
            return SlabAction(
                ackSeq: -1,
                shouldAck: false,
                isBgOrigin: parsed.isBgOrigin,
                isMorePending: parsed.isMorePending,
                watchProtoVer: parsed.protoVer,
                segmentsCommitted: 0,
                rejectedReason: "tag_mismatch",
                queueDrained: false
            )
        }
        guard parsed.protoVer == GarminSlv3Protocol.protoVersion else {
            return SlabAction(
                ackSeq: -1,
                shouldAck: false,
                isBgOrigin: parsed.isBgOrigin,
                isMorePending: parsed.isMorePending,
                watchProtoVer: parsed.protoVer,
                segmentsCommitted: 0,
                rejectedReason: "version_mismatch",
                queueDrained: false
            )
        }

        let devDir = self.deviceDirectory(for: deviceKey)
        do {
            try self.ensureDirectory(devDir)
        } catch {
            return SlabAction(
                ackSeq: -1,
                shouldAck: false,
                isBgOrigin: parsed.isBgOrigin,
                isMorePending: parsed.isMorePending,
                watchProtoVer: parsed.protoVer,
                segmentsCommitted: 0,
                rejectedReason: "storage_unavailable",
                queueDrained: false
            )
        }

        var state = self.readState(in: devDir)
        var committed = 0

        if state.contiguousAckSeq < 0 {
            if parsed.seq == 0 {
                state.contiguousAckSeq = -1
            } else if parsed.isSegStart {
                // Fresh phone install catching a watch mid-stream: bootstrap cleanly at a segment start.
                state.contiguousAckSeq = parsed.seq - 1
            }
        } else if parsed.seq == 0 && state.contiguousAckSeq > 0 {
            // Watch storage was wiped cleanly after a prior session; seal any open segment first.
            let (resetCommitted, allSealed) = await self.sealAllOpenSegments(in: devDir, deviceKey: deviceKey, state: &state)
            committed += resetCommitted
            if !allSealed {
                try? self.writeState(state, in: devDir)
                return SlabAction(
                    ackSeq: state.contiguousAckSeq,
                    shouldAck: false,
                    isBgOrigin: parsed.isBgOrigin,
                    isMorePending: parsed.isMorePending,
                    watchProtoVer: parsed.protoVer,
                    segmentsCommitted: committed,
                    rejectedReason: "prior_segment_commit_failed",
                    queueDrained: false
                )
            }
            state.contiguousAckSeq = -1
        }

        // Duplicate of already-acknowledged slab: return existing cumulative ACK idempotently.
        if parsed.seq <= state.contiguousAckSeq {
            return SlabAction(
                ackSeq: state.contiguousAckSeq,
                shouldAck: (parsed.isAckReq || parsed.isBgOrigin) && state.contiguousAckSeq >= 0,
                isBgOrigin: parsed.isBgOrigin,
                isMorePending: parsed.isMorePending,
                watchProtoVer: parsed.protoVer,
                segmentsCommitted: 0,
                rejectedReason: nil,
                queueDrained: parsed.isAckReq && !parsed.isMorePending && state.contiguousAckSeq >= parsed.seq
            )
        }

        // Persist raw slab atomically to disk BEFORE advancing any cursor or ACK.
        let segDir = devDir.appendingPathComponent(self.segmentKey(segId: parsed.segId, segEpochSec: parsed.segEpochSec), isDirectory: true)
        do {
            try self.ensureDirectory(segDir)
            let slabURL = segDir.appendingPathComponent(self.slabFileName(seq: parsed.seq), isDirectory: false)
            if !FileManager.default.fileExists(atPath: slabURL.path) {
                try self.writeAtomic(rawSlab, to: slabURL)
            }
        } catch {
            return SlabAction(
                ackSeq: state.contiguousAckSeq,
                shouldAck: false,
                isBgOrigin: parsed.isBgOrigin,
                isMorePending: parsed.isMorePending,
                watchProtoVer: parsed.protoVer,
                segmentsCommitted: committed,
                rejectedReason: "slab_write_failed",
                queueDrained: false
            )
        }

        let (newAck, newlyCommitted) = await self.advanceContiguousAndSeal(in: devDir, deviceKey: deviceKey, state: &state)
        committed += newlyCommitted
        state.contiguousAckSeq = newAck
        try? self.writeState(state, in: devDir)

        return SlabAction(
            ackSeq: state.contiguousAckSeq,
            shouldAck: (parsed.isAckReq || parsed.isBgOrigin) && state.contiguousAckSeq >= 0,
            isBgOrigin: parsed.isBgOrigin,
            isMorePending: parsed.isMorePending,
            watchProtoVer: parsed.protoVer,
            segmentsCommitted: committed,
            rejectedReason: nil,
            queueDrained: parsed.isAckReq && !parsed.isMorePending && state.contiguousAckSeq >= parsed.seq
        )
    }

    func currentAckSeq(deviceKey: String) -> Int64 {
        let devDir = self.deviceDirectory(for: deviceKey)
        guard FileManager.default.fileExists(atPath: devDir.path) else { return -1 }
        return self.readState(in: devDir).contiguousAckSeq
    }

    private func advanceContiguousAndSeal(in devDir: URL, deviceKey: String, state: inout DeviceState) async -> (Int64, Int) {
        var slabIndex: [Int64: (URL, GarminSlv3Protocol.Slv3Slab)] = [:]
        for segDir in self.segmentDirectories(in: devDir) {
            for slab in self.loadSortedSlabs(in: segDir) {
                slabIndex[slab.seq] = (segDir, slab)
            }
        }

        var cursor = state.contiguousAckSeq
        var committed = 0

        while true {
            let nextSeq = cursor + 1
            guard let (segDir, slab) = slabIndex[nextSeq] else { break }

            // Recover orphaned pre-crash segments (all slabs <= cursor) oldest-first before advancing into nextSeq.
            let orphanDirs = self.segmentDirectories(in: devDir)
                .filter { $0.lastPathComponent != segDir.lastPathComponent }
            var orphanCommitFailed = false
            for oldDir in orphanDirs {
                let oldSlabs = self.loadSortedSlabs(in: oldDir)
                if oldSlabs.isEmpty {
                    try? FileManager.default.removeItem(at: oldDir)
                    continue
                }
                if oldSlabs.allSatisfy({ $0.seq <= cursor }) {
                    switch await self.commitSegmentDir(oldDir, deviceKey: deviceKey, maxSeq: cursor, forcedPartial: true, state: &state) {
                    case .committed:
                        committed += 1
                    case .skipped:
                        break
                    case .failed:
                        orphanCommitFailed = true
                    }
                    if orphanCommitFailed { break }
                }
            }
            if orphanCommitFailed { break }

            if slab.isSegEnd {
                switch await self.commitSegmentDir(segDir, deviceKey: deviceKey, maxSeq: nextSeq, forcedPartial: slab.isSegPartial, state: &state) {
                case .committed:
                    committed += 1
                case .skipped:
                    break
                case .failed:
                    // Custody commit failed; do not advance ACK past nextSeq so the watch retries.
                    return (cursor, committed)
                }
            }
            cursor = nextSeq
        }

        return (cursor, committed)
    }

    private func sealAllOpenSegments(in devDir: URL, deviceKey: String, state: inout DeviceState) async -> (Int, Bool) {
        var committed = 0
        for segDir in self.segmentDirectories(in: devDir) {
            let slabs = self.loadSortedSlabs(in: segDir)
            if slabs.isEmpty {
                try? FileManager.default.removeItem(at: segDir)
                continue
            }
            guard let highestInSeg = slabs.last?.seq else { continue }
            switch await self.commitSegmentDir(segDir, deviceKey: deviceKey, maxSeq: highestInSeg, forcedPartial: true, state: &state) {
            case .committed:
                committed += 1
            case .skipped:
                break
            case .failed:
                return (committed, false)
            }
            if highestInSeg > state.contiguousAckSeq {
                state.contiguousAckSeq = highestInSeg
            }
        }
        return (committed, true)
    }

    private func commitSegmentDir(
        _ segDir: URL,
        deviceKey: String,
        maxSeq: Int64,
        forcedPartial: Bool,
        state: inout DeviceState
    ) async -> SegmentCommitStatus {
        let slabs = self.loadSortedSlabs(in: segDir).filter { $0.seq <= maxSeq }
        guard let first = slabs.first, let last = slabs.last else {
            try? FileManager.default.removeItem(at: segDir)
            return .skipped
        }

        var hasGap = false
        if slabs.count > 1 {
            for idx in 1..<slabs.count where slabs[idx].seq != slabs[idx - 1].seq + 1 {
                hasGap = true
                break
            }
        }

        if !first.isSegStart {
            // Mid-segment tail after fresh phone install lacks OggS OpusHead/OpusTags headers.
            try? FileManager.default.removeItem(at: segDir)
            return .skipped
        }

        var audioBytes = Data(capacity: slabs.reduce(0) { $0 + $1.payload.count })
        for slab in slabs {
            audioBytes.append(slab.payload)
        }
        if audioBytes.isEmpty {
            try? FileManager.default.removeItem(at: segDir)
            return .skipped
        }

        let itemID = GarminSlv3Protocol.deterministicSegmentID(
            deviceKey: deviceKey,
            segEpochSec: first.segEpochSec,
            segId: first.segId
        )
        let idKey = itemID.uuidString.lowercased()
        if state.committedSegmentIDs.contains(idKey) {
            try? FileManager.default.removeItem(at: segDir)
            return .skipped
        }

        let isPartial = forcedPartial || hasGap || last.isSegPartial || !last.isSegEnd
        let durationSec: Int
        if !isPartial && (295_000...305_000).contains(last.relMs) {
            durationSec = 300
        } else {
            durationSec = min(max(Int((last.relMs + 2_500) / 1_000), 1), 3600)
        }

        let clock = GarminSlv3Protocol.watchLocalSegmentClock(
            segEpochSec: first.segEpochSec,
            tzOffsetMin: first.tzOffsetMin,
            durationSec: durationSec,
            referenceTimeZone: self.referenceTimeZone()
        )
        let segment = GarminCommittedSegment(
            itemID: itemID,
            deviceKey: deviceKey,
            segId: first.segId,
            day: clock.day,
            segment: clock.segment,
            startedAt: clock.startedAt,
            durationSeconds: clock.durationSeconds,
            zoneId: clock.zoneId,
            utcOffsetSeconds: clock.utcOffsetSeconds,
            isPartial: isPartial,
            audioData: audioBytes
        )

        switch await self.commitSegment(segment) {
        case .committed, .duplicate:
            state.committedSegmentIDs.append(idKey)
            if state.committedSegmentIDs.count > Self.maxRememberedCommittedIDs {
                state.committedSegmentIDs.removeFirst(state.committedSegmentIDs.count - Self.maxRememberedCommittedIDs)
            }
            try? FileManager.default.removeItem(at: segDir)
            return .committed
        case .failed:
            return .failed
        }
    }

    private func segmentDirectories(in devDir: URL) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: devDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { url in
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                return isDir && url.lastPathComponent.hasPrefix("seg_")
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func loadSortedSlabs(in segDir: URL) -> [GarminSlv3Protocol.Slv3Slab] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: segDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return files
            .filter { url in
                let name = url.lastPathComponent
                return name.hasPrefix("slab_") && name.hasSuffix(".bin")
            }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url),
                      let parsed = GarminSlv3Protocol.parseSlv3(data),
                      parsed.tagOk
                else {
                    return nil
                }
                return parsed
            }
            .sorted { $0.seq < $1.seq }
    }

    private func deviceDirectory(for deviceKey: String) -> URL {
        let safe = deviceKey
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9_-]", with: "_", options: .regularExpression)
        let folder = safe.isEmpty ? "dev_default" : "dev_\(safe)"
        return self.rootURL.appendingPathComponent(folder, isDirectory: true)
    }

    private func segmentKey(segId: Int, segEpochSec: Int64) -> String {
        String(format: "seg_%010lld_%05d", segEpochSec, segId)
    }

    private func slabFileName(seq: Int64) -> String {
        String(format: "slab_%010lld.bin", seq)
    }

    private func stateURL(in devDir: URL) -> URL {
        devDir.appendingPathComponent("state.json", isDirectory: false)
    }

    private func readState(in devDir: URL) -> DeviceState {
        let url = self.stateURL(in: devDir)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(DeviceState.self, from: data)
        else {
            return DeviceState()
        }
        return decoded
    }

    private func writeState(_ state: DeviceState, in devDir: URL) throws {
        let data = try JSONEncoder().encode(state)
        try self.writeAtomic(data, to: self.stateURL(in: devDir))
    }

    private func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
    }

    private func writeAtomic(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
