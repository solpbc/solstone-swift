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
    case conflict
    case failed(String)
}

/// Durable, crash-safe phone-side SLV3 slab spool and segment assembler.
///
/// Invariants:
/// - Every valid slab is written atomically before any cumulative ACK advances.
/// - A segment's closing slab is never acknowledged until `commitSegment` confirms durable phone custody.
/// - When the watch rewinds to sequence 0 after a lost reply, each replayed slab is verified canonically
///   against held open slabs or committed prefix digests (ignoring only volatile header flags `0x1C`)
///   before advancing the ACK past it or sealing prior open segments.
/// - Conflicting payloads under a reused `(deviceKey, segEpochSec, segId)` are preserved under a
///   deterministic SHA-256-disambiguated identifier rather than silently dropped or spliced.
/// - Duplicate retransmissions are idempotent; out-of-order slabs are held without skipping gaps.
/// - Unsealed segments superseded by a newer `segId` (watch reboot/crash) are recovered as partial
///   segments stamped with their actual elapsed duration rather than dropped or marked 300s.
/// - An answer covers a slab only if this phone has it or the watch says it is confirmed already. The one
///   exception is a guess for watch apps that can't say (`watchCameRound`).
/// - The end of a segment whose start went to another phone becomes a segment of its own through `restOf`.
///   What isn't in it is kept in `aside_*`, which nothing deletes.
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
        /// The slab is held, but nothing says where to start, so the watch gets no answer.
        var heldWithoutStart = false
    }

    /// The end of a clip as a clip of its own. `skippedMs` is how much of the clip came before it, and
    /// `leftOut` says that some of what was received isn't in `audio`.
    nonisolated struct Rest: Sendable {
        let skippedMs: Int64
        let lengthMs: Int64
        let leftOut: Bool
        let audio: Data
    }

    private struct PrefixDigest: Codable, Equatable, Sendable {
        let seq: Int64
        let sha256: String
        let isSegEnd: Bool
    }

    private struct DeviceState: Codable, Equatable, Sendable {
        var contiguousAckSeq: Int64 = -1
        var committedSegmentIDs: [String] = []
        var committedSegmentDigests: [String: String] = [:]
        var committedPrefixDigests: [PrefixDigest] = []
        var replayVerifiedSeq: Int64?
        var replayBaseSeq: Int64 = -1
        var replayPhase: Int = 0
        var replayGen: Int64 = 0

        init(
            contiguousAckSeq: Int64 = -1,
            committedSegmentIDs: [String] = [],
            committedSegmentDigests: [String: String] = [:],
            committedPrefixDigests: [PrefixDigest] = [],
            replayVerifiedSeq: Int64? = nil,
            replayBaseSeq: Int64 = -1,
            replayPhase: Int = 0,
            replayGen: Int64 = 0
        ) {
            self.contiguousAckSeq = contiguousAckSeq
            self.committedSegmentIDs = committedSegmentIDs
            self.committedSegmentDigests = committedSegmentDigests
            self.committedPrefixDigests = committedPrefixDigests
            self.replayVerifiedSeq = replayVerifiedSeq
            self.replayBaseSeq = replayBaseSeq
            self.replayPhase = replayPhase
            self.replayGen = replayGen
        }

        private enum CodingKeys: String, CodingKey {
            case contiguousAckSeq
            case committedSegmentIDs
            case committedSegmentDigests
            case committedPrefixDigests
            case replayVerifiedSeq
            case replayBaseSeq
            case replayPhase
            case replayGen
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Keep contiguousAckSeq required so `{}` fails closed instead of decoding as a fresh device.
            self.contiguousAckSeq = try container.decode(Int64.self, forKey: .contiguousAckSeq)
            let rawIDs = try container.decodeIfPresent([String].self, forKey: .committedSegmentIDs) ?? []
            // Deduplicate keeping the latest occurrence so older copies cannot evict a live digest.
            var seen: Set<String> = []
            var dedupedReversed: [String] = []
            dedupedReversed.reserveCapacity(rawIDs.count)
            for rawID in rawIDs.reversed() {
                let lowered = rawID.lowercased()
                if seen.insert(lowered).inserted {
                    dedupedReversed.append(lowered)
                }
            }
            self.committedSegmentIDs = dedupedReversed.reversed()

            let rawDigests = try container.decodeIfPresent([String: String].self, forKey: .committedSegmentDigests) ?? [:]
            var normalizedDigests: [String: String] = [:]
            normalizedDigests.reserveCapacity(rawDigests.count)
            for (key, value) in rawDigests {
                normalizedDigests[key.lowercased()] = value.lowercased()
            }
            self.committedSegmentDigests = normalizedDigests

            let rawPrefix = try container.decodeIfPresent([PrefixDigest].self, forKey: .committedPrefixDigests) ?? []
            self.committedPrefixDigests = rawPrefix.map {
                PrefixDigest(seq: $0.seq, sha256: $0.sha256.lowercased(), isSegEnd: $0.isSegEnd)
            }
            self.replayVerifiedSeq = try container.decodeIfPresent(Int64.self, forKey: .replayVerifiedSeq)
            self.replayBaseSeq = try container.decodeIfPresent(Int64.self, forKey: .replayBaseSeq) ?? -1
            self.replayPhase = try container.decodeIfPresent(Int.self, forKey: .replayPhase) ?? 0
            self.replayGen = try container.decodeIfPresent(Int64.self, forKey: .replayGen) ?? 0
        }
    }

    private struct LoadedSlab {
        let url: URL
        let segDir: URL
        let parsed: GarminSlv3Protocol.Slv3Slab
        let raw: Data
    }

    private enum OpenSlabLookup {
        case found(LoadedSlab)
        case missing
        case readError
    }

    private enum HeldSlabLookup {
        case open(LoadedSlab)
        case committed(sha256: String, isSegEnd: Bool)
        case missing
        case readError
    }

    private enum SegmentCommitStatus {
        case committed
        case skipped
        case failed
        case readFailed
        case stateWriteFailed
        case storageUnavailable
    }

    private struct AdvanceResult {
        let cursor: Int64
        let committed: Int
        let errorReason: String?
    }

    private enum SpoolIOError: Error {
        case readFailed
        case storageUnavailable
    }

    private static let maxRememberedCommittedIDs = 512
    private static let prefixDigestCap: Int64 = Int64(GarminSlv3Protocol.ringCapacitySlabs)

    private let rootURL: URL
    private let referenceTimeZone: @Sendable () -> TimeZone
    private let restOf: @Sendable (Data) -> Rest?
    private let onSetAside: @Sendable () -> Void
    private let commitSegment: @Sendable (GarminCommittedSegment) async -> GarminCommitOutcome

    private var inFlightOnSlab: Bool = false
    private var onSlabWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        rootURL: URL,
        referenceTimeZone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent },
        restOf: @escaping @Sendable (Data) -> Rest? = { _ in nil },
        onSetAside: @escaping @Sendable () -> Void = {},
        commitSegment: @escaping @Sendable (GarminCommittedSegment) async -> GarminCommitOutcome
    ) {
        self.rootURL = rootURL
        self.referenceTimeZone = referenceTimeZone
        self.restOf = restOf
        self.onSetAside = onSetAside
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

    private func acquireOnSlabLock() async {
        if !self.inFlightOnSlab {
            self.inFlightOnSlab = true
            return
        }
        await withCheckedContinuation { continuation in
            self.onSlabWaiters.append(continuation)
        }
    }

    private func releaseOnSlabLock() {
        if !self.onSlabWaiters.isEmpty {
            let next = self.onSlabWaiters.removeFirst()
            next.resume()
        } else {
            self.inFlightOnSlab = false
        }
    }

    func onSlab(deviceKey: String, rawSlab: Data) async -> SlabAction {
        await self.acquireOnSlabLock()
        defer { self.releaseOnSlabLock() }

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
            return self.rejectedAction("tag_mismatch", ackSeq: -1, parsed: parsed, committed: 0)
        }
        guard parsed.protoVer == GarminSlv3Protocol.protoVersion else {
            return self.rejectedAction("version_mismatch", ackSeq: -1, parsed: parsed, committed: 0)
        }

        let devDir = self.deviceDirectory(for: deviceKey)
        do {
            try self.ensureDirectory(devDir)
        } catch {
            return self.rejectedAction("storage_unavailable", ackSeq: -1, parsed: parsed, committed: 0)
        }

        var state: DeviceState
        do {
            state = try self.readState(in: devDir)
        } catch {
            return self.rejectedAction("storage_read_failed", ackSeq: -1, parsed: parsed, committed: 0)
        }
        var persisted = state
        var committed = 0

        // Complete any interrupted two-phase replay transition before handling the incoming slab.
        if state.replayPhase == 1 || state.replayPhase == 2 {
            let (transitionCommitted, transitionError) = await self.completeReplayTransition(
                in: devDir,
                deviceKey: deviceKey,
                state: &state,
                persisted: &persisted
            )
            committed += transitionCommitted
            if let transitionError {
                let ack = parsed.seq == 0 ? -1 : self.effectiveAckSeq(persisted)
                return self.rejectedAction(transitionError, ackSeq: ack, parsed: parsed, committed: committed)
            }
        }

        // Sweep any leftover replay staging entries while idle.
        if state.replayPhase == 0 && state.replayVerifiedSeq == nil {
            do {
                try self.removeInactiveReplayEntries(in: devDir, keeping: nil)
            } catch {
                let ack = parsed.seq == 0 ? -1 : self.effectiveAckSeq(persisted)
                return self.rejectedAction("storage_unavailable", ackSeq: ack, parsed: parsed, committed: committed)
            }
        }

        // Sequence 0 when the spool already holds state (including contiguousAckSeq == 0 or mid-replay).
        if state.contiguousAckSeq >= 0 && parsed.seq == 0 {
            return await self.handleSeqZero(
                in: devDir,
                deviceKey: deviceKey,
                parsed: parsed,
                rawSlab: rawSlab,
                state: &state,
                persisted: &persisted,
                committed: &committed
            )
        }

        // Active replay verification for seq > 0.
        if state.replayVerifiedSeq != nil && parsed.seq > 0 {
            return await self.handleActiveReplay(
                in: devDir,
                deviceKey: deviceKey,
                parsed: parsed,
                rawSlab: rawSlab,
                state: &state,
                persisted: &persisted,
                committed: &committed
            )
        }

        // Where to start, for a phone with no memory of this watch or one that was away while another
        // phone confirmed slabs. The watch has let go of all it says is confirmed.
        let noMemory = state.contiguousAckSeq < 0
        do {
            var startsHere = parsed.seq == 0 || parsed.isFirstUnconfirmed
            if !startsHere && noMemory {
                startsHere = try self.watchCameRound(to: parsed, in: devDir)
            }
            if startsHere && (noMemory || state.contiguousAckSeq < parsed.seq - 1) {
                if try self.holdsOlderNumbers(in: devDir, than: parsed) {
                    let (sealed, sealError) = await self.sealOpenSegments(
                        in: devDir, deviceKey: deviceKey, startedBefore: parsed.segEpochSec, state: &state, persisted: &persisted
                    )
                    committed += sealed
                    if let sealError {
                        return self.rejectedAction(
                            sealError, ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed
                        )
                    }
                }
                state.contiguousAckSeq = parsed.seq - 1
            }
        } catch {
            return self.rejectedAction(
                "storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed
            )
        }

        // Duplicate of already-acknowledged slab during normal operation.
        if parsed.seq <= state.contiguousAckSeq {
            switch self.lookupHeldSlab(in: devDir, seq: parsed.seq, state: state) {
            case .open(let existing):
                if !GarminSlv3Protocol.slabsCanonicallyEqual(existing.raw, rawSlab) {
                    return self.rejectedAction("slab_conflict", ackSeq: -1, parsed: parsed, committed: committed)
                }
            case .committed(let expectedSha, _):
                if GarminSlv3Protocol.canonicalSlabSha256(rawSlab) != expectedSha {
                    return self.rejectedAction("slab_conflict", ackSeq: -1, parsed: parsed, committed: committed)
                }
            case .readError:
                return self.rejectedAction(
                    "storage_read_failed",
                    ackSeq: self.effectiveAckSeq(persisted),
                    parsed: parsed,
                    committed: committed
                )
            case .missing:
                break
            }
            return self.okAction(parsed: parsed, state: persisted, committed: committed)
        }

        // Normal operation (or fresh-device fallthrough): parsed.seq > contiguousAckSeq.
        let expectedSegKey = self.segmentKey(segId: parsed.segId, segEpochSec: parsed.segEpochSec)
        let failAck = parsed.seq == 0 ? -1 : self.effectiveAckSeq(persisted)
        switch self.lookupOpenSlab(in: devDir, seq: parsed.seq) {
        case .readError:
            return self.rejectedAction("storage_read_failed", ackSeq: failAck, parsed: parsed, committed: committed)
        case .found(let existing):
            if existing.segDir.lastPathComponent != expectedSegKey
                || !GarminSlv3Protocol.slabsCanonicallyEqual(existing.raw, rawSlab)
            {
                return self.rejectedAction("slab_conflict", ackSeq: failAck, parsed: parsed, committed: committed)
            }
            // Canonically equal staged slab already exists; still advance/seal.
        case .missing:
            let segDir = devDir.appendingPathComponent(expectedSegKey, isDirectory: true)
            let slabURL = segDir.appendingPathComponent(self.slabFileName(seq: parsed.seq), isDirectory: false)
            do {
                try self.ensureDirectory(segDir)
                try self.writeAtomic(rawSlab, to: slabURL)
            } catch {
                return self.rejectedAction("slab_write_failed", ackSeq: failAck, parsed: parsed, committed: committed)
            }
        }

        let adv = await self.advanceContiguousAndSeal(in: devDir, deviceKey: deviceKey, state: &state, persisted: &persisted)
        committed += adv.committed
        if let err = adv.errorReason {
            let errAck = (parsed.seq == 0 && persisted.contiguousAckSeq < 0) ? -1 : self.effectiveAckSeq(persisted)
            return self.rejectedAction(err, ackSeq: errAck, parsed: parsed, committed: committed)
        }
        state.contiguousAckSeq = adv.cursor
        self.prunePrefixDigestsIfEligible(&state)
        if state != persisted {
            do {
                try self.writeState(state, in: devDir)
                persisted = state
            } catch {
                let errAck = (parsed.seq == 0 && persisted.contiguousAckSeq < 0) ? -1 : self.effectiveAckSeq(persisted)
                return self.rejectedAction("state_write_failed", ackSeq: errAck, parsed: parsed, committed: committed)
            }
        }
        return self.okAction(parsed: parsed, state: persisted, committed: committed)
    }

    func currentAckSeq(deviceKey: String) -> Int64 {
        let devDir = self.deviceDirectory(for: deviceKey)
        guard let state = try? self.readState(in: devDir) else {
            return -1
        }
        return self.effectiveAckSeq(state)
    }

    private func handleSeqZero(
        in devDir: URL,
        deviceKey: String,
        parsed: GarminSlv3Protocol.Slv3Slab,
        rawSlab: Data,
        state: inout DeviceState,
        persisted: inout DeviceState,
        committed: inout Int
    ) async -> SlabAction {
        let held = self.lookupHeldSlab(in: devDir, seq: 0, state: state)
        let isMatch: Bool
        switch held {
        case .readError:
            return self.rejectedAction("storage_read_failed", ackSeq: -1, parsed: parsed, committed: committed)
        case .missing:
            isMatch = false
        case .open(let existing):
            isMatch = GarminSlv3Protocol.slabsCanonicallyEqual(existing.raw, rawSlab)
        case .committed(let expectedSha, _):
            isMatch = GarminSlv3Protocol.canonicalSlabSha256(rawSlab) == expectedSha
        }

        if !isMatch {
            // Genuine reset or divergence at seq 0: stage into a new replay generation before persisting state.
            let newGen = state.replayGen + 1
            let newReplayDir = self.replayDirectory(in: devDir, gen: newGen)
            do {
                try self.removeItemIfPresent(newReplayDir)
            } catch {
                return self.rejectedAction("storage_unavailable", ackSeq: -1, parsed: parsed, committed: committed)
            }
            do {
                try self.ensureDirectory(newReplayDir)
                try self.writeAtomic(rawSlab, to: newReplayDir.appendingPathComponent(self.slabFileName(seq: 0), isDirectory: false))
            } catch {
                return self.rejectedAction("slab_write_failed", ackSeq: -1, parsed: parsed, committed: committed)
            }
            var nextState = state
            nextState.replayBaseSeq = -1
            nextState.replayVerifiedSeq = nil
            nextState.replayPhase = 1
            nextState.replayGen = newGen
            do {
                try self.writeState(nextState, in: devDir)
            } catch {
                return self.rejectedAction("state_write_failed", ackSeq: -1, parsed: parsed, committed: committed)
            }
            state = nextState
            persisted = nextState
            do {
                try self.removeInactiveReplayEntries(in: devDir, keeping: newReplayDir.lastPathComponent)
            } catch {
                return self.rejectedAction("storage_unavailable", ackSeq: -1, parsed: parsed, committed: committed)
            }
            let (transitionCommitted, transitionError) = await self.completeReplayTransition(
                in: devDir,
                deviceKey: deviceKey,
                state: &state,
                persisted: &persisted
            )
            committed += transitionCommitted
            if let transitionError {
                return self.rejectedAction(
                    transitionError,
                    ackSeq: self.effectiveAckSeq(persisted),
                    parsed: parsed,
                    committed: committed
                )
            }
            return self.okAction(parsed: parsed, state: persisted, committed: committed)
        }

        // Canonical match at seq 0.
        if state.contiguousAckSeq == 0 {
            var nextState = state
            nextState.replayVerifiedSeq = nil
            nextState.replayBaseSeq = -1
            nextState.replayPhase = 0
            nextState.replayGen = 0
            if nextState != persisted {
                do {
                    try self.writeState(nextState, in: devDir)
                } catch {
                    return self.rejectedAction("state_write_failed", ackSeq: -1, parsed: parsed, committed: committed)
                }
                state = nextState
                persisted = nextState
            }
            do {
                try self.removeInactiveReplayEntries(in: devDir, keeping: nil)
            } catch {
                return self.rejectedAction(
                    "storage_unavailable",
                    ackSeq: self.effectiveAckSeq(persisted),
                    parsed: parsed,
                    committed: committed
                )
            }
            return self.okAction(parsed: parsed, state: persisted, committed: committed)
        }

        // contiguousAckSeq > 0: enter (or restart) replay verification in a fresh generation.
        let newGen = state.replayGen + 1
        let newReplayDir = self.replayDirectory(in: devDir, gen: newGen)
        do {
            try self.removeItemIfPresent(newReplayDir)
        } catch {
            return self.rejectedAction("storage_unavailable", ackSeq: -1, parsed: parsed, committed: committed)
        }
        var nextState = state
        switch held {
        case .committed(_, isSegEnd: true):
            nextState.replayBaseSeq = 0
        case .committed(_, isSegEnd: false):
            nextState.replayBaseSeq = -1
            do {
                try self.ensureDirectory(newReplayDir)
                try self.writeAtomic(rawSlab, to: newReplayDir.appendingPathComponent(self.slabFileName(seq: 0), isDirectory: false))
            } catch {
                return self.rejectedAction("slab_write_failed", ackSeq: -1, parsed: parsed, committed: committed)
            }
        case .open:
            nextState.replayBaseSeq = -1
        case .missing, .readError:
            return self.rejectedAction("storage_read_failed", ackSeq: -1, parsed: parsed, committed: committed)
        }
        nextState.replayVerifiedSeq = 0
        nextState.replayPhase = 0
        nextState.replayGen = newGen
        do {
            try self.writeState(nextState, in: devDir)
        } catch {
            return self.rejectedAction("state_write_failed", ackSeq: -1, parsed: parsed, committed: committed)
        }
        state = nextState
        persisted = nextState
        do {
            try self.removeInactiveReplayEntries(in: devDir, keeping: newReplayDir.lastPathComponent)
        } catch {
            return self.rejectedAction(
                "storage_unavailable",
                ackSeq: self.effectiveAckSeq(persisted),
                parsed: parsed,
                committed: committed
            )
        }
        return self.okAction(parsed: parsed, state: persisted, committed: committed)
    }

    private func handleActiveReplay(
        in devDir: URL,
        deviceKey: String,
        parsed: GarminSlv3Protocol.Slv3Slab,
        rawSlab: Data,
        state: inout DeviceState,
        persisted: inout DeviceState,
        committed: inout Int
    ) async -> SlabAction {
        guard let verifiedSeq = state.replayVerifiedSeq else {
            return self.rejectedAction("storage_read_failed", ackSeq: -1, parsed: parsed, committed: committed)
        }
        let replayDir = self.replayDirectory(in: devDir, gen: state.replayGen)

        if parsed.seq <= verifiedSeq {
            switch self.lookupHeldSlab(in: devDir, seq: parsed.seq, state: state) {
            case .open(let existing):
                if GarminSlv3Protocol.slabsCanonicallyEqual(existing.raw, rawSlab) {
                    return self.okAction(parsed: parsed, state: persisted, committed: committed)
                }
                return self.rejectedAction("replay_slab_mismatch", ackSeq: -1, parsed: parsed, committed: committed)
            case .committed(let expectedSha, _):
                if GarminSlv3Protocol.canonicalSlabSha256(rawSlab) == expectedSha {
                    return self.okAction(parsed: parsed, state: persisted, committed: committed)
                }
                return self.rejectedAction("replay_slab_mismatch", ackSeq: -1, parsed: parsed, committed: committed)
            case .missing:
                return self.rejectedAction("replay_slab_mismatch", ackSeq: -1, parsed: parsed, committed: committed)
            case .readError:
                return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
            }
        }

        if parsed.seq > verifiedSeq + 1 {
            let replayURL = replayDir.appendingPathComponent(self.slabFileName(seq: parsed.seq), isDirectory: false)
            let existing: LoadedSlab?
            do {
                existing = try self.readOptionalValidatedSlab(at: replayURL, expectedSeq: parsed.seq)
            } catch {
                return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
            }
            if let existing {
                if !GarminSlv3Protocol.slabsCanonicallyEqual(existing.raw, rawSlab) {
                    return self.rejectedAction("replay_slab_mismatch", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                }
            } else {
                do {
                    try self.ensureDirectory(replayDir)
                    try self.writeAtomic(rawSlab, to: replayURL)
                } catch {
                    return self.rejectedAction("slab_write_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                }
            }
            return SlabAction(
                ackSeq: verifiedSeq,
                shouldAck: (parsed.isAckReq || parsed.isBgOrigin) && verifiedSeq >= 0,
                isBgOrigin: parsed.isBgOrigin,
                isMorePending: parsed.isMorePending,
                watchProtoVer: parsed.protoVer,
                segmentsCommitted: committed,
                rejectedReason: nil,
                queueDrained: false
            )
        }

        // parsed.seq == verifiedSeq + 1: verify contiguously while nextSeq <= contiguousAckSeq.
        var workState = state
        var nextSeq = verifiedSeq + 1
        while nextSeq <= workState.contiguousAckSeq {
            let candidateRaw: Data
            if nextSeq == parsed.seq {
                candidateRaw = rawSlab
            } else {
                let stagedURL = replayDir.appendingPathComponent(self.slabFileName(seq: nextSeq), isDirectory: false)
                let staged: LoadedSlab?
                do {
                    staged = try self.readOptionalValidatedSlab(at: stagedURL, expectedSeq: nextSeq)
                } catch {
                    return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                }
                guard let staged else { break }
                candidateRaw = staged.raw
            }

            let held = self.lookupHeldSlab(in: devDir, seq: nextSeq, state: workState)
            switch held {
            case .readError:
                return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
            case .open(let existing) where GarminSlv3Protocol.slabsCanonicallyEqual(existing.raw, candidateRaw):
                workState.replayVerifiedSeq = nextSeq
            case .committed(let expectedSha, let isSegEnd)
                where GarminSlv3Protocol.canonicalSlabSha256(candidateRaw) == expectedSha:
                if !isSegEnd && nextSeq == parsed.seq {
                    do {
                        try self.ensureDirectory(replayDir)
                        try self.writeAtomic(
                            candidateRaw,
                            to: replayDir.appendingPathComponent(self.slabFileName(seq: nextSeq), isDirectory: false)
                        )
                    } catch {
                        return self.rejectedAction("slab_write_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                    }
                }
                workState.replayVerifiedSeq = nextSeq
                if isSegEnd {
                    workState.replayBaseSeq = nextSeq
                }
            default:
                // Divergence at nextSeq: materialize open prefix slabs and verify committed prefix slabs in replayDir.
                if workState.replayBaseSeq + 1 < nextSeq {
                    for k in (workState.replayBaseSeq + 1)..<nextSeq {
                        switch self.lookupHeldSlab(in: devDir, seq: k, state: workState) {
                        case .open(let openPrefix):
                            do {
                                try self.ensureDirectory(replayDir)
                                try self.writeAtomic(
                                    openPrefix.raw,
                                    to: replayDir.appendingPathComponent(self.slabFileName(seq: k), isDirectory: false)
                                )
                            } catch {
                                return self.rejectedAction("slab_write_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                            }
                        case .committed(let expectedSha, _):
                            let prefixURL = replayDir.appendingPathComponent(self.slabFileName(seq: k), isDirectory: false)
                            let staged: LoadedSlab?
                            do {
                                staged = try self.readOptionalValidatedSlab(at: prefixURL, expectedSeq: k)
                            } catch {
                                return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                            }
                            guard let staged,
                                  GarminSlv3Protocol.canonicalSlabSha256(staged.raw) == expectedSha
                            else {
                                return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                            }
                        case .missing, .readError:
                            return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                        }
                    }
                }
                do {
                    try self.ensureDirectory(replayDir)
                    try self.writeAtomic(
                        candidateRaw,
                        to: replayDir.appendingPathComponent(self.slabFileName(seq: nextSeq), isDirectory: false)
                    )
                } catch {
                    return self.rejectedAction("slab_write_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                }
                workState.replayPhase = 1
                do {
                    try self.writeState(workState, in: devDir)
                } catch {
                    return self.rejectedAction("state_write_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                }
                state = workState
                persisted = workState
                let (transitionCommitted, transitionError) = await self.completeReplayTransition(
                    in: devDir,
                    deviceKey: deviceKey,
                    state: &state,
                    persisted: &persisted
                )
                committed += transitionCommitted
                if let transitionError {
                    return self.rejectedAction(
                        transitionError,
                        ackSeq: self.effectiveAckSeq(persisted),
                        parsed: parsed,
                        committed: committed
                    )
                }
                return self.okAction(parsed: parsed, state: persisted, committed: committed)
            }
            nextSeq += 1
        }

        // Loop finished without divergence.
        if workState.replayVerifiedSeq == workState.contiguousAckSeq {
            let replaySlabs: [LoadedSlab]
            do {
                replaySlabs = try self.listReplaySlabs(in: replayDir)
            } catch {
                return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
            }
            let hasHigher = replaySlabs.contains { $0.parsed.seq > workState.contiguousAckSeq }
            if hasHigher {
                workState.replayBaseSeq = workState.contiguousAckSeq
                workState.replayVerifiedSeq = nil
                workState.replayPhase = 2
                do {
                    try self.writeState(workState, in: devDir)
                } catch {
                    return self.rejectedAction("state_write_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                }
                state = workState
                persisted = workState
                let (transitionCommitted, transitionError) = await self.completeReplayTransition(
                    in: devDir,
                    deviceKey: deviceKey,
                    state: &state,
                    persisted: &persisted
                )
                committed += transitionCommitted
                if let transitionError {
                    return self.rejectedAction(
                        transitionError,
                        ackSeq: self.effectiveAckSeq(persisted),
                        parsed: parsed,
                        committed: committed
                    )
                }
                return self.okAction(parsed: parsed, state: persisted, committed: committed)
            }

            workState.replayVerifiedSeq = nil
            workState.replayBaseSeq = -1
            workState.replayPhase = 0
            workState.replayGen = 0
            self.prunePrefixDigestsIfEligible(&workState)
            do {
                try self.writeState(workState, in: devDir)
            } catch {
                return self.rejectedAction("state_write_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
            }
            state = workState
            persisted = workState
            do {
                try self.removeInactiveReplayEntries(in: devDir, keeping: nil)
            } catch {
                return self.rejectedAction("storage_unavailable", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
            }
            return self.okAction(parsed: parsed, state: persisted, committed: committed)
        }

        // Still mid-replay (replayVerifiedSeq < contiguousAckSeq).
        do {
            try self.writeState(workState, in: devDir)
        } catch {
            return self.rejectedAction("state_write_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
        }
        state = workState
        persisted = workState

        if let currentVerified = state.replayVerifiedSeq {
            let replayEntries: [(seq: Int64, url: URL)]
            let openSeqs: Set<Int64>
            do {
                replayEntries = try self.listReplaySlabEntries(in: replayDir)
                openSeqs = try self.openSlabSequences(in: devDir)
            } catch {
                return self.rejectedAction("storage_read_failed", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
            }
            for (seq, url) in replayEntries where seq <= currentVerified {
                if seq <= state.replayBaseSeq || openSeqs.contains(seq) {
                    do {
                        try self.removeItemIfPresent(url)
                    } catch {
                        return self.rejectedAction("storage_unavailable", ackSeq: self.effectiveAckSeq(persisted), parsed: parsed, committed: committed)
                    }
                }
            }
        }
        return self.okAction(parsed: parsed, state: persisted, committed: committed)
    }

    private func completeReplayTransition(
        in devDir: URL,
        deviceKey: String,
        state: inout DeviceState,
        persisted: inout DeviceState
    ) async -> (committed: Int, errorReason: String?) {
        var committed = 0

        if state.replayPhase == 1 {
            let (sealedCommitted, sealError) = await self.sealOpenSegments(
                in: devDir,
                deviceKey: deviceKey,
                state: &state,
                persisted: &persisted
            )
            committed += sealedCommitted
            if let sealError {
                return (committed, sealError)
            }
            var phase2 = state
            phase2.replayPhase = 2
            phase2.replayVerifiedSeq = nil
            do {
                try self.writeState(phase2, in: devDir)
            } catch {
                return (committed, "state_write_failed")
            }
            state = phase2
            persisted = phase2
        }

        if state.replayPhase == 2 {
            let replayDir = self.replayDirectory(in: devDir, gen: state.replayGen)
            let replaySlabs: [LoadedSlab]
            do {
                replaySlabs = try self.listReplaySlabs(in: replayDir)
            } catch {
                return (committed, "storage_read_failed")
            }

            // Pre-scan pass before moving or writing any file so conflicts unwind cleanly without deadlocking.
            for loaded in replaySlabs where loaded.parsed.seq > state.replayBaseSeq {
                let expectedSegKey = self.segmentKey(segId: loaded.parsed.segId, segEpochSec: loaded.parsed.segEpochSec)
                switch self.lookupOpenSlab(in: devDir, seq: loaded.parsed.seq) {
                case .readError:
                    return (committed, "storage_read_failed")
                case .found(let existing):
                    if existing.segDir.lastPathComponent != expectedSegKey
                        || !GarminSlv3Protocol.slabsCanonicallyEqual(existing.raw, loaded.raw)
                    {
                        var unwound = state
                        unwound.contiguousAckSeq = state.replayBaseSeq
                        unwound.committedPrefixDigests = unwound.committedPrefixDigests.filter { $0.seq <= unwound.contiguousAckSeq }
                        unwound.replayPhase = 0
                        unwound.replayVerifiedSeq = nil
                        unwound.replayBaseSeq = -1
                        unwound.replayGen = 0
                        self.prunePrefixDigestsIfEligible(&unwound)
                        do {
                            try self.writeState(unwound, in: devDir)
                        } catch {
                            return (committed, "state_write_failed")
                        }
                        state = unwound
                        persisted = unwound
                        do {
                            try self.removeInactiveReplayEntries(in: devDir, keeping: nil)
                        } catch {
                            return (committed, "storage_unavailable")
                        }
                        return (committed, "slab_conflict")
                    }
                case .missing:
                    break
                }
            }

            // Apply pass.
            for loaded in replaySlabs {
                if loaded.parsed.seq <= state.replayBaseSeq {
                    do {
                        try self.removeItemIfPresent(loaded.url)
                    } catch {
                        return (committed, "storage_unavailable")
                    }
                    continue
                }
                let segDir = devDir.appendingPathComponent(
                    self.segmentKey(segId: loaded.parsed.segId, segEpochSec: loaded.parsed.segEpochSec),
                    isDirectory: true
                )
                let destURL = segDir.appendingPathComponent(self.slabFileName(seq: loaded.parsed.seq), isDirectory: false)
                let existingDest: LoadedSlab?
                do {
                    existingDest = try self.readOptionalValidatedSlab(at: destURL, expectedSeq: loaded.parsed.seq)
                } catch {
                    return (committed, "storage_read_failed")
                }
                if existingDest == nil {
                    do {
                        try self.ensureDirectory(segDir)
                        try self.writeAtomic(loaded.raw, to: destURL)
                    } catch {
                        return (committed, "slab_write_failed")
                    }
                }
                do {
                    try self.removeItemIfPresent(loaded.url)
                } catch {
                    return (committed, "storage_unavailable")
                }
            }

            do {
                try self.removeItemIfPresent(replayDir)
            } catch {
                return (committed, "storage_unavailable")
            }

            var nextState = state
            nextState.contiguousAckSeq = state.replayBaseSeq
            nextState.committedPrefixDigests = nextState.committedPrefixDigests.filter { $0.seq <= nextState.contiguousAckSeq }
            nextState.replayPhase = 0
            nextState.replayVerifiedSeq = nil
            nextState.replayBaseSeq = -1
            nextState.replayGen = 0
            self.prunePrefixDigestsIfEligible(&nextState)
            do {
                try self.writeState(nextState, in: devDir)
            } catch {
                return (committed, "state_write_failed")
            }
            state = nextState
            persisted = nextState

            let adv = await self.advanceContiguousAndSeal(in: devDir, deviceKey: deviceKey, state: &state, persisted: &persisted)
            committed += adv.committed
            if let err = adv.errorReason {
                return (committed, err)
            }
            state.contiguousAckSeq = adv.cursor
            self.prunePrefixDigestsIfEligible(&state)
            if state != persisted {
                do {
                    try self.writeState(state, in: devDir)
                } catch {
                    return (committed, "state_write_failed")
                }
                persisted = state
            }
        }

        return (committed, nil)
    }

    private func advanceContiguousAndSeal(
        in devDir: URL,
        deviceKey: String,
        state: inout DeviceState,
        persisted: inout DeviceState
    ) async -> AdvanceResult {
        let segDirs: [URL]
        do {
            segDirs = try self.segmentDirectories(in: devDir)
        } catch {
            return AdvanceResult(cursor: state.contiguousAckSeq, committed: 0, errorReason: "storage_read_failed")
        }

        var slabIndex: [Int64: (URL, LoadedSlab)] = [:]
        for segDir in segDirs {
            let slabs: [LoadedSlab]
            do {
                slabs = try self.loadSortedSlabs(in: segDir)
            } catch {
                return AdvanceResult(cursor: state.contiguousAckSeq, committed: 0, errorReason: "storage_read_failed")
            }
            for loaded in slabs {
                if slabIndex[loaded.parsed.seq] != nil {
                    return AdvanceResult(cursor: state.contiguousAckSeq, committed: 0, errorReason: "storage_read_failed")
                }
                slabIndex[loaded.parsed.seq] = (segDir, loaded)
            }
        }

        var cursor = state.contiguousAckSeq
        var committed = 0

        while true {
            let nextSeq = cursor + 1
            guard let (segDir, loaded) = slabIndex[nextSeq] else { break }
            let slab = loaded.parsed

            // Recover orphaned pre-crash segments (all slabs <= cursor) oldest-first before advancing into nextSeq.
            let currentSegDirs: [URL]
            do {
                currentSegDirs = try self.segmentDirectories(in: devDir)
            } catch {
                return AdvanceResult(cursor: cursor, committed: committed, errorReason: "storage_read_failed")
            }
            let orphanDirs = currentSegDirs.filter { $0.lastPathComponent != segDir.lastPathComponent }
            var orphanCommitFailed = false
            for oldDir in orphanDirs {
                let oldSlabs: [LoadedSlab]
                do {
                    oldSlabs = try self.loadSortedSlabs(in: oldDir)
                } catch {
                    return AdvanceResult(cursor: cursor, committed: committed, errorReason: "storage_read_failed")
                }
                if oldSlabs.isEmpty {
                    do {
                        try self.removeItemIfPresent(oldDir)
                    } catch {
                        return AdvanceResult(cursor: cursor, committed: committed, errorReason: "storage_unavailable")
                    }
                    continue
                }
                if oldSlabs.allSatisfy({ $0.parsed.seq <= cursor }) {
                    let status = await self.commitSegmentDir(
                        oldDir,
                        in: devDir,
                        deviceKey: deviceKey,
                        maxSeq: cursor,
                        forcedPartial: true,
                        recordPrefixDigests: true,
                        committedCursor: cursor,
                        state: &state,
                        persisted: &persisted
                    )
                    switch status {
                    case .committed:
                        committed += 1
                    case .skipped:
                        break
                    case .failed:
                        orphanCommitFailed = true
                    case .readFailed:
                        return AdvanceResult(cursor: cursor, committed: committed, errorReason: "storage_read_failed")
                    case .stateWriteFailed:
                        return AdvanceResult(cursor: cursor, committed: committed, errorReason: "state_write_failed")
                    case .storageUnavailable:
                        return AdvanceResult(cursor: cursor, committed: committed, errorReason: "storage_unavailable")
                    }
                    if orphanCommitFailed { break }
                }
            }
            if orphanCommitFailed { break }

            if slab.isSegEnd {
                let status = await self.commitSegmentDir(
                    segDir,
                    in: devDir,
                    deviceKey: deviceKey,
                    maxSeq: nextSeq,
                    forcedPartial: slab.isSegPartial,
                    recordPrefixDigests: true,
                    committedCursor: nextSeq,
                    state: &state,
                    persisted: &persisted
                )
                switch status {
                case .committed:
                    committed += 1
                case .skipped:
                    break
                case .failed:
                    // Custody commit failed; do not advance ACK past nextSeq so the watch retries.
                    return AdvanceResult(cursor: cursor, committed: committed, errorReason: nil)
                case .readFailed:
                    return AdvanceResult(cursor: cursor, committed: committed, errorReason: "storage_read_failed")
                case .stateWriteFailed:
                    return AdvanceResult(cursor: cursor, committed: committed, errorReason: "state_write_failed")
                case .storageUnavailable:
                    return AdvanceResult(cursor: cursor, committed: committed, errorReason: "storage_unavailable")
                }
            }
            cursor = nextSeq
        }

        return AdvanceResult(cursor: cursor, committed: committed, errorReason: nil)
    }

    private func sealOpenSegments(
        in devDir: URL,
        deviceKey: String,
        startedBefore: Int64 = .max,
        state: inout DeviceState,
        persisted: inout DeviceState
    ) async -> (committed: Int, errorReason: String?) {
        let segDirs: [URL]
        do {
            segDirs = try self.segmentDirectories(in: devDir)
        } catch {
            return (0, "storage_read_failed")
        }
        var committed = 0
        for segDir in segDirs {
            let slabs: [LoadedSlab]
            do {
                slabs = try self.loadSortedSlabs(in: segDir)
            } catch {
                return (committed, "storage_read_failed")
            }
            if slabs.isEmpty {
                do {
                    try self.removeItemIfPresent(segDir)
                } catch {
                    return (committed, "storage_unavailable")
                }
                continue
            }
            guard let highestInSeg = slabs.last?.parsed.seq, slabs[0].parsed.segEpochSec < startedBefore else { continue }
            let status = await self.commitSegmentDir(
                segDir,
                in: devDir,
                deviceKey: deviceKey,
                maxSeq: highestInSeg,
                forcedPartial: true,
                recordPrefixDigests: false,
                committedCursor: nil,
                state: &state,
                persisted: &persisted
            )
            switch status {
            case .committed:
                committed += 1
            case .skipped:
                break
            case .failed:
                return (committed, "prior_segment_commit_failed")
            case .readFailed:
                return (committed, "storage_read_failed")
            case .stateWriteFailed:
                return (committed, "state_write_failed")
            case .storageUnavailable:
                return (committed, "storage_unavailable")
            }
        }
        return (committed, nil)
    }

    private func commitSegmentDir(
        _ segDir: URL,
        in devDir: URL,
        deviceKey: String,
        maxSeq: Int64,
        forcedPartial: Bool,
        recordPrefixDigests: Bool,
        committedCursor: Int64?,
        state: inout DeviceState,
        persisted: inout DeviceState
    ) async -> SegmentCommitStatus {
        let allSlabs: [LoadedSlab]
        do {
            allSlabs = try self.loadSortedSlabs(in: segDir)
        } catch {
            return .readFailed
        }
        let slabs = allSlabs.filter { $0.parsed.seq <= maxSeq }
        guard let firstLoaded = slabs.first, let lastLoaded = slabs.last else {
            do {
                try self.removeItemIfPresent(segDir)
            } catch {
                return .storageUnavailable
            }
            return .skipped
        }
        let first = firstLoaded.parsed
        let last = lastLoaded.parsed

        var hasGap = false
        if slabs.count > 1 {
            for idx in 1..<slabs.count where slabs[idx].parsed.seq != slabs[idx - 1].parsed.seq + 1 {
                hasGap = true
                break
            }
        }

        // Not all of it will be in the journal, so it is set aside and not removed.
        var keep = false
        func finalizeSkipped() -> SegmentCommitStatus {
            var nextState = state
            if recordPrefixDigests {
                self.appendPrefixDigestsIfEligible(slabs: slabs, hasGap: hasGap, into: &nextState)
                if let committedCursor, committedCursor > nextState.contiguousAckSeq {
                    nextState.contiguousAckSeq = committedCursor
                }
                self.prunePrefixDigestsIfEligible(&nextState)
            }
            if nextState != persisted {
                do {
                    try self.writeState(nextState, in: devDir)
                } catch {
                    return .stateWriteFailed
                }
                state = nextState
                persisted = nextState
            }
            do {
                try keep ? self.setAside(segDir) : self.removeItemIfPresent(segDir)
            } catch {
                return .storageUnavailable
            }
            return .skipped
        }

        var audioBytes = Data(capacity: slabs.reduce(0) { $0 + $1.parsed.payload.count })
        for loaded in slabs {
            audioBytes.append(loaded.parsed.payload)
        }
        if audioBytes.isEmpty {
            return finalizeSkipped()
        }
        var rest: Rest?
        if !first.isSegStart {
            // The start went to another phone, and this can't be played without it.
            keep = true
            guard let playable = self.restOf(audioBytes) else { return finalizeSkipped() }
            // A rest with a hole in it has only its longest part in the journal.
            keep = hasGap || playable.leftOut
            rest = playable
            audioBytes = playable.audio
        }
        let startSec = first.segEpochSec + (rest?.skippedMs ?? 0) / 1_000

        let audioSha256 = GarminSlv3Protocol.dataSha256Hex(audioBytes)
        let baseItemID = GarminSlv3Protocol.deterministicSegmentID(
            deviceKey: deviceKey,
            segEpochSec: startSec,
            segId: first.segId
        )
        let baseKey = baseItemID.uuidString.lowercased()
        let altItemID = GarminSlv3Protocol.deterministicSegmentID(
            deviceKey: deviceKey,
            segEpochSec: startSec,
            segId: first.segId,
            contentSha256: audioSha256
        )
        let altKey = altItemID.uuidString.lowercased()

        var targetItemID = baseItemID
        var targetKey = baseKey
        var usedDisambiguatedID = false
        if let existingDigest = state.committedSegmentDigests[baseKey] {
            if existingDigest == audioSha256 {
                return finalizeSkipped()
            }
            if state.committedSegmentDigests[altKey] == audioSha256 {
                return finalizeSkipped()
            }
            targetItemID = altItemID
            targetKey = altKey
            usedDisambiguatedID = true
        }

        let isPartial = rest != nil || forcedPartial || hasGap || last.isSegPartial || !last.isSegEnd
        let durationSec: Int
        if let rest {
            durationSec = min(max(Int((rest.lengthMs + 500) / 1_000), 1), 3600)
        } else if !isPartial && (295_000...305_000).contains(last.relMs) {
            durationSec = 300
        } else {
            durationSec = min(max(Int((last.relMs + 2_500) / 1_000), 1), 3600)
        }

        let clock = GarminSlv3Protocol.watchLocalSegmentClock(
            segEpochSec: startSec,
            tzOffsetMin: first.tzOffsetMin,
            durationSec: durationSec,
            referenceTimeZone: self.referenceTimeZone()
        )
        func makeSegment(itemID: UUID) -> GarminCommittedSegment {
            GarminCommittedSegment(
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
        }

        var outcome = await self.commitSegment(makeSegment(itemID: targetItemID))
        if outcome == .conflict && !usedDisambiguatedID {
            if state.committedSegmentDigests[altKey] == audioSha256 {
                return finalizeSkipped()
            }
            targetItemID = altItemID
            targetKey = altKey
            outcome = await self.commitSegment(makeSegment(itemID: altItemID))
        }

        switch outcome {
        case .committed, .duplicate:
            var nextState = state
            self.recordCommittedSegment(idKey: targetKey, audioSha256: audioSha256, into: &nextState)
            if recordPrefixDigests {
                self.appendPrefixDigestsIfEligible(slabs: slabs, hasGap: hasGap, into: &nextState)
                if let committedCursor, committedCursor > nextState.contiguousAckSeq {
                    nextState.contiguousAckSeq = committedCursor
                }
                self.prunePrefixDigestsIfEligible(&nextState)
            }
            do {
                try self.writeState(nextState, in: devDir)
            } catch {
                return .stateWriteFailed
            }
            state = nextState
            persisted = nextState
            do {
                try keep ? self.setAside(segDir) : self.removeItemIfPresent(segDir)
            } catch {
                return .storageUnavailable
            }
            return .committed
        case .conflict, .failed:
            return .failed
        }
    }

    private func recordCommittedSegment(idKey: String, audioSha256: String, into state: inout DeviceState) {
        let loweredKey = idKey.lowercased()
        state.committedSegmentIDs.removeAll { $0 == loweredKey }
        state.committedSegmentIDs.append(loweredKey)
        state.committedSegmentDigests[loweredKey] = audioSha256.lowercased()
        if state.committedSegmentIDs.count > Self.maxRememberedCommittedIDs {
            let excess = state.committedSegmentIDs.count - Self.maxRememberedCommittedIDs
            let evicted = Array(state.committedSegmentIDs.prefix(excess))
            state.committedSegmentIDs.removeFirst(excess)
            for oldKey in evicted {
                state.committedSegmentDigests.removeValue(forKey: oldKey)
            }
        }
    }

    private func appendPrefixDigestsIfEligible(slabs: [LoadedSlab], hasGap: Bool, into state: inout DeviceState) {
        guard state.replayPhase == 0, !hasGap,
              let first = slabs.first, let last = slabs.last,
              last.parsed.seq < Self.prefixDigestCap
        else {
            return
        }
        let expectedStart = (state.committedPrefixDigests.last?.seq ?? -1) + 1
        guard first.parsed.seq == expectedStart else { return }
        for loaded in slabs {
            state.committedPrefixDigests.append(
                PrefixDigest(
                    seq: loaded.parsed.seq,
                    sha256: GarminSlv3Protocol.canonicalSlabSha256(loaded.raw),
                    isSegEnd: loaded.parsed.isSegEnd
                )
            )
        }
    }

    private func prunePrefixDigestsIfEligible(_ state: inout DeviceState) {
        if state.replayPhase == 0 && state.replayVerifiedSeq == nil && state.contiguousAckSeq >= Self.prefixDigestCap {
            state.committedPrefixDigests.removeAll()
        }
    }

    private func effectiveAckSeq(_ state: DeviceState) -> Int64 {
        switch state.replayPhase {
        case 1:
            return state.replayVerifiedSeq ?? -1
        case 2:
            return state.replayBaseSeq
        default:
            if let verified = state.replayVerifiedSeq {
                return verified
            }
            return state.contiguousAckSeq
        }
    }

    private func okAction(parsed: GarminSlv3Protocol.Slv3Slab, state: DeviceState, committed: Int) -> SlabAction {
        let ack = self.effectiveAckSeq(state)
        return SlabAction(
            ackSeq: ack,
            shouldAck: (parsed.isAckReq || parsed.isBgOrigin) && ack >= 0,
            isBgOrigin: parsed.isBgOrigin,
            isMorePending: parsed.isMorePending,
            watchProtoVer: parsed.protoVer,
            segmentsCommitted: committed,
            rejectedReason: nil,
            queueDrained: parsed.isAckReq && !parsed.isMorePending && ack >= parsed.seq,
            heldWithoutStart: (parsed.isAckReq || parsed.isBgOrigin) && ack < 0
        )
    }

    private func rejectedAction(
        _ reason: String,
        ackSeq: Int64,
        parsed: GarminSlv3Protocol.Slv3Slab,
        committed: Int
    ) -> SlabAction {
        SlabAction(
            ackSeq: ackSeq,
            shouldAck: false,
            isBgOrigin: parsed.isBgOrigin,
            isMorePending: parsed.isMorePending,
            watchProtoVer: parsed.protoVer,
            segmentsCommitted: committed,
            rejectedReason: reason,
            queueDrained: false
        )
    }

    private func lookupHeldSlab(in devDir: URL, seq: Int64, state: DeviceState) -> HeldSlabLookup {
        switch self.lookupOpenSlab(in: devDir, seq: seq) {
        case .found(let loaded):
            return .open(loaded)
        case .readError:
            return .readError
        case .missing:
            break
        }
        if seq >= 0 && seq < Int64(state.committedPrefixDigests.count) {
            let entry = state.committedPrefixDigests[Int(seq)]
            if entry.seq == seq {
                return .committed(sha256: entry.sha256, isSegEnd: entry.isSegEnd)
            }
            return .readError
        }
        return .missing
    }

    private func lookupOpenSlab(in devDir: URL, seq: Int64) -> OpenSlabLookup {
        let segDirs: [URL]
        do {
            segDirs = try self.segmentDirectories(in: devDir)
        } catch {
            return .readError
        }
        let fileName = self.slabFileName(seq: seq)
        var match: LoadedSlab?
        for segDir in segDirs {
            let url = segDir.appendingPathComponent(fileName, isDirectory: false)
            let loaded: LoadedSlab?
            do {
                loaded = try self.readOptionalValidatedSlab(at: url, expectedSeq: seq, segDir: segDir)
            } catch {
                return .readError
            }
            if let loaded {
                if match != nil {
                    // Duplicate slab_<seq>.bin across two seg_* directories.
                    return .readError
                }
                match = loaded
            }
        }
        return match.map(OpenSlabLookup.found) ?? .missing
    }

    /// A guess, for watch apps that can't say which slabs are confirmed. An unanswered watch goes back to
    /// the first unconfirmed slab, so that is the lowest one held when it comes again. A second copy alone
    /// is no sign of that: the watch also repeats a slab when one send fails. Neither are slabs from before
    /// the watch app was installed again. In the middle of a clip even this isn't enough, and the phone
    /// waits.
    private func watchCameRound(to slab: GarminSlv3Protocol.Slv3Slab, in devDir: URL) throws -> Bool {
        guard slab.madeWith == GarminSlv3Protocol.madeBeforeMarks, slab.isSegStart,
              try self.openSlabSequences(in: devDir).min() == slab.seq
        else { return false }
        let held = try self.segmentDirectories(in: devDir).flatMap { try self.loadSortedSlabs(in: $0) }.map(\.parsed)
        return held.contains { $0.seq == slab.seq && $0.segEpochSec == slab.segEpochSec }
            && (slab.isBgOrigin || (slab.isAckReq && !slab.isMorePending)
                || held.contains { $0.seq > slab.seq && $0.segEpochSec >= slab.segEpochSec })
    }

    /// Installing the watch app again starts its numbers from zero. Slabs held from before then must not
    /// be taken for the new ones with the same numbers.
    private func holdsOlderNumbers(in devDir: URL, than slab: GarminSlv3Protocol.Slv3Slab) throws -> Bool {
        try self.segmentDirectories(in: devDir).contains { dir in
            try self.loadSortedSlabs(in: dir).contains {
                $0.parsed.seq >= slab.seq && $0.parsed.segEpochSec < slab.segEpochSec
            }
        }
    }

    private func segmentDirectories(in devDir: URL) throws -> [URL] {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: devDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw SpoolIOError.readFailed
        }
        var result: [URL] = []
        for url in entries where url.lastPathComponent.hasPrefix("seg_") {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else {
                throw SpoolIOError.readFailed
            }
            result.append(url)
        }
        return result.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func loadSortedSlabs(in segDir: URL) throws -> [LoadedSlab] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: segDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw SpoolIOError.readFailed
        }
        var loaded: [LoadedSlab] = []
        for url in files {
            let name = url.lastPathComponent
            guard name.hasPrefix("slab_") && name.hasSuffix(".bin") else { continue }
            guard let expectedSeq = self.parseSlabSeq(fromFileName: name) else {
                throw SpoolIOError.readFailed
            }
            loaded.append(try self.readValidatedSlab(at: url, expectedSeq: expectedSeq, segDir: segDir))
        }
        return loaded.sorted { $0.parsed.seq < $1.parsed.seq }
    }

    private func listReplaySlabEntries(in replayDir: URL) throws -> [(seq: Int64, url: URL)] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: replayDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            if Self.isFileNotFoundError(error) {
                return []
            }
            throw SpoolIOError.readFailed
        }
        var entries: [(seq: Int64, url: URL)] = []
        for url in files {
            let name = url.lastPathComponent
            guard name.hasPrefix("slab_") && name.hasSuffix(".bin") else { continue }
            guard let seq = self.parseSlabSeq(fromFileName: name) else {
                throw SpoolIOError.readFailed
            }
            entries.append((seq, url))
        }
        return entries.sorted { $0.seq < $1.seq }
    }

    private func openSlabSequences(in devDir: URL) throws -> Set<Int64> {
        var seqs: Set<Int64> = []
        for segDir in try self.segmentDirectories(in: devDir) {
            let files: [URL]
            do {
                files = try FileManager.default.contentsOfDirectory(
                    at: segDir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )
            } catch {
                throw SpoolIOError.readFailed
            }
            for url in files {
                let name = url.lastPathComponent
                guard name.hasPrefix("slab_") && name.hasSuffix(".bin") else { continue }
                guard let seq = self.parseSlabSeq(fromFileName: name) else {
                    throw SpoolIOError.readFailed
                }
                if !seqs.insert(seq).inserted {
                    throw SpoolIOError.readFailed
                }
            }
        }
        return seqs
    }

    private func listReplaySlabs(in replayDir: URL) throws -> [LoadedSlab] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: replayDir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            if Self.isFileNotFoundError(error) {
                return []
            }
            throw SpoolIOError.readFailed
        }
        var loaded: [LoadedSlab] = []
        for url in files {
            let name = url.lastPathComponent
            guard name.hasPrefix("slab_") && name.hasSuffix(".bin") else { continue }
            guard let expectedSeq = self.parseSlabSeq(fromFileName: name) else {
                throw SpoolIOError.readFailed
            }
            loaded.append(try self.readValidatedSlab(at: url, expectedSeq: expectedSeq, segDir: replayDir))
        }
        return loaded.sorted { $0.parsed.seq < $1.parsed.seq }
    }

    private func readOptionalValidatedSlab(at url: URL, expectedSeq: Int64, segDir: URL? = nil) throws -> LoadedSlab? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if Self.isFileNotFoundError(error) {
                return nil
            }
            throw SpoolIOError.readFailed
        }
        return try self.parseValidatedSlab(data, url: url, expectedSeq: expectedSeq, segDir: segDir ?? url.deletingLastPathComponent())
    }

    private func readValidatedSlab(at url: URL, expectedSeq: Int64, segDir: URL) throws -> LoadedSlab {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw SpoolIOError.readFailed
        }
        return try self.parseValidatedSlab(data, url: url, expectedSeq: expectedSeq, segDir: segDir)
    }

    private func parseValidatedSlab(_ data: Data, url: URL, expectedSeq: Int64, segDir: URL) throws -> LoadedSlab {
        guard let parsed = GarminSlv3Protocol.parseSlv3(data),
              parsed.tagOk,
              parsed.protoVer == GarminSlv3Protocol.protoVersion,
              parsed.seq == expectedSeq
        else {
            throw SpoolIOError.readFailed
        }
        return LoadedSlab(url: url, segDir: segDir, parsed: parsed, raw: data)
    }

    private func parseSlabSeq(fromFileName name: String) -> Int64? {
        guard name.hasPrefix("slab_") && name.hasSuffix(".bin") else { return nil }
        let start = name.index(name.startIndex, offsetBy: 5)
        let end = name.index(name.endIndex, offsetBy: -4)
        let digits = name[start..<end]
        guard !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let seq = Int64(digits), seq >= 0
        else {
            return nil
        }
        return seq
    }

    private func removeInactiveReplayEntries(in devDir: URL, keeping keepName: String?) throws {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: devDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw SpoolIOError.storageUnavailable
        }
        for url in entries {
            let name = url.lastPathComponent
            if (name == "replay" || name.hasPrefix("replay_")) && name != keepName {
                try self.removeItemIfPresent(url)
            }
        }
    }

    private func removeItemIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            if Self.isFileNotFoundError(error) {
                return
            }
            throw SpoolIOError.storageUnavailable
        }
    }

    private func setAside(_ segDir: URL) throws {
        let name = "aside_\(segDir.lastPathComponent)"
        let taken = Set(try FileManager.default.contentsOfDirectory(atPath: segDir.deletingLastPathComponent().path))
        var free = name
        var n = 2
        while taken.contains(free) {
            free = "\(name)_\(n)"
            n += 1
        }
        try FileManager.default.moveItem(at: segDir, to: segDir.deletingLastPathComponent().appendingPathComponent(free, isDirectory: true))
        self.onSetAside()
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

    private func replayDirectory(in devDir: URL, gen: Int64) -> URL {
        devDir.appendingPathComponent("replay_\(gen)", isDirectory: true)
    }

    private func slabFileName(seq: Int64) -> String {
        String(format: "slab_%010lld.bin", seq)
    }

    private func stateURL(in devDir: URL) -> URL {
        devDir.appendingPathComponent("state.json", isDirectory: false)
    }

    private func readState(in devDir: URL) throws -> DeviceState {
        let url = self.stateURL(in: devDir)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if Self.isFileNotFoundError(error) {
                return DeviceState()
            }
            throw SpoolIOError.readFailed
        }
        let decoded: DeviceState
        do {
            decoded = try JSONDecoder().decode(DeviceState.self, from: data)
        } catch {
            throw SpoolIOError.readFailed
        }
        guard Self.isValidState(decoded) else {
            throw SpoolIOError.readFailed
        }
        return decoded
    }

    private static func isValidState(_ state: DeviceState) -> Bool {
        guard state.contiguousAckSeq >= -1 else { return false }
        guard (0...2).contains(state.replayPhase) else { return false }
        guard state.replayGen >= 0 else { return false }
        if state.replayPhase == 2 && state.replayVerifiedSeq != nil {
            return false
        }
        if let verified = state.replayVerifiedSeq {
            guard verified >= 0, verified < state.contiguousAckSeq else { return false }
            guard state.replayBaseSeq >= -1, state.replayBaseSeq <= verified else { return false }
        } else {
            switch state.replayPhase {
            case 0, 1:
                guard state.replayBaseSeq == -1 else { return false }
            case 2:
                guard state.replayBaseSeq >= -1 else { return false }
                if state.contiguousAckSeq >= 0 {
                    guard state.replayBaseSeq <= state.contiguousAckSeq else { return false }
                } else {
                    guard state.replayBaseSeq == -1 else { return false }
                }
            default:
                return false
            }
        }
        guard Int64(state.committedPrefixDigests.count) <= Self.prefixDigestCap else { return false }
        if state.contiguousAckSeq >= Self.prefixDigestCap && !state.committedPrefixDigests.isEmpty {
            return false
        }
        for (idx, entry) in state.committedPrefixDigests.enumerated() {
            if entry.seq != Int64(idx) || !Self.isLowerHex64(entry.sha256) {
                return false
            }
        }
        for value in state.committedSegmentDigests.values {
            if !Self.isLowerHex64(value) {
                return false
            }
        }
        return true
    }

    private static func isLowerHex64(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    private static func isFileNotFoundError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            if nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError {
                return true
            }
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return Self.isFileNotFoundError(underlying)
        }
        return false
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
