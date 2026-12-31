// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Crypto
import Foundation

/// Wire-compatible Swift codec for the solstone Garmin watch app (`SLV3` audio slabs and
/// `SLVS` local link-status frames). Matches `solstone-garmin/source/VoiceProtocol.mc` byte-for-byte.
nonisolated enum GarminSlv3Protocol {
    static let solstoneGarminAppID = "c7b3e841-9d2a-4f6b-a108-6e4c2b9f3d12"
    static let solstoneGarminAppIDHex = "c7b3e8419d2a4f6ba1086e4c2b9f3d12"
    static let solstoneGarminStoreID = "460c00fe-ce74-44bc-b305-3ade8e474d57"
    static let companionLinkURL = "https://go.solstone.app/garmin"

    static let protoVersion: Int = 1
    static let headerSize: Int = 28
    static let statusSize: Int = 24

    static let audioFileName = "audio.ogg"
    static let audioContentType = "audio/ogg"

    static let flagSegStart: UInt8 = 1
    static let flagSegEnd: UInt8 = 2
    static let flagAckReq: UInt8 = 4
    static let flagMorePending: UInt8 = 8
    static let flagBgOrigin: UInt8 = 16
    static let flagSegPartial: UInt8 = 32
    static let volatileFlagsMask: UInt8 = flagAckReq | flagMorePending | flagBgOrigin
    static let canonicalFlagsKeepMask: UInt8 = ~volatileFlagsMask
    static let ringCapacitySlabs: Int = 960

    // Header byte 23 says how a slab was made. It never changes, however often the slab is sent.
    static let madeBeforeMarks = 0 // by a watch app that can't say which slabs are confirmed
    static let madeWithOthersWaiting = 1
    static let madeWithNothingWaiting = 2

    static let endNone: Int = 0
    static let endUserStop: Int = 1
    static let endStorageFull: Int = 2
    static let endMicDenied: Int = 3
    static let endMicError: Int = 4
    static let endUnexpected: Int = 5

    static let bgDoorbellDelaySeconds: TimeInterval = 2.5

    static func matchesSolstoneAppID(_ appID: String?) -> Bool {
        guard let appID else { return false }
        let normalized = appID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        return !normalized.isEmpty && normalized == self.solstoneGarminAppIDHex
    }

    static func fastTag16(_ bytes: Data, offset: Int, length: Int) -> UInt16 {
        var hash: UInt32 = UInt32(length & 0xFFFF)
        if length > 0 {
            let samples = min(length, 16)
            bytes.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for k in 0..<samples {
                    let idx = samples == 1 ? 0 : ((k * (length - 1)) / (samples - 1))
                    let byteValue = UInt32(base[offset + idx])
                    hash = ((hash &* 33) &+ byteValue &+ UInt32(k)) & 0xFFFF
                }
            }
        }
        return UInt16(hash & 0xFFFF)
    }

    static func isSlv3(_ raw: Data) -> Bool {
        guard raw.count >= self.headerSize else { return false }
        return raw.withUnsafeBytes { buf in
            let p = buf.bindMemory(to: UInt8.self)
            return p[0] == 0x53 && p[1] == 0x4C && p[2] == 0x56 && p[3] == 0x33
        }
    }

    static func isSlvs(_ raw: Data) -> Bool {
        guard raw.count >= self.statusSize else { return false }
        return raw.withUnsafeBytes { buf in
            let p = buf.bindMemory(to: UInt8.self)
            return p[0] == 0x53 && p[1] == 0x4C && p[2] == 0x56 && p[3] == 0x53
        }
    }

    /// Extracts raw binary bytes delivered by the Connect IQ iOS SDK (`Data` / `NSData`, or a fallback byte array).
    static func extractBinaryPayload(_ message: Any?) -> Data? {
        if let data = message as? Data {
            return data
        }
        if let nsData = message as? NSData {
            return nsData as Data
        }
        if let numbers = message as? [NSNumber] {
            var out = Data(capacity: numbers.count)
            for num in numbers {
                out.append(UInt8(truncatingIfNeeded: num.intValue))
            }
            return out
        }
        return nil
    }

    struct Slv3Slab: Equatable, Sendable {
        let protoVer: Int
        let flags: UInt8
        let segId: Int
        let seq: Int64
        let segEpochSec: Int64
        let tzOffsetMin: Int
        let relMs: Int64
        let rateKhz: Int
        let payloadLen: Int
        let wireTag16: UInt16
        let tagOk: Bool
        let payload: Data
        let madeWith: Int

        /// The watch says that every slab before this one is confirmed, so it will never send them again.
        var isFirstUnconfirmed: Bool {
            (self.isMorePending && !self.isAckReq) || self.madeWith == GarminSlv3Protocol.madeWithNothingWaiting
        }
        var isSegStart: Bool { (self.flags & GarminSlv3Protocol.flagSegStart) != 0 }
        var isSegEnd: Bool { (self.flags & GarminSlv3Protocol.flagSegEnd) != 0 }
        var isAckReq: Bool { (self.flags & GarminSlv3Protocol.flagAckReq) != 0 }
        var isMorePending: Bool { (self.flags & GarminSlv3Protocol.flagMorePending) != 0 }
        var isBgOrigin: Bool { (self.flags & GarminSlv3Protocol.flagBgOrigin) != 0 }
        var isSegPartial: Bool { (self.flags & GarminSlv3Protocol.flagSegPartial) != 0 }
    }

    struct SlvsStatus: Equatable, Sendable {
        let protoVer: Int
        let batPct: Int
        let segId: Int
        let freeKb: Int
        let writeMaxMs: Int
        let droppedChunks: Int
        let bgWakeCount: Int
        let resetCount: Int
        let txErrs: Int
        let pendingSlabs: Int
        let statusFlags: UInt8
        let lastEndReason: Int

        var charging: Bool { (self.statusFlags & 1) != 0 }
        var stalled: Bool { (self.statusFlags & 2) != 0 }
        var storageFull: Bool { (self.statusFlags & 4) != 0 }
        var liveAudio: Bool { (self.statusFlags & 8) != 0 }
        var interrupted: Bool { (self.statusFlags & 16) != 0 }
    }

    struct WatchSegmentClock: Equatable, Sendable {
        let day: String
        let segment: String
        let startedAt: Date
        let durationSeconds: Int
        let zoneId: String
        let utcOffsetSeconds: Int
    }

    static func parseSlv3(_ raw: Data) -> Slv3Slab? {
        guard self.isSlv3(raw) else { return nil }
        let bytes = Array(raw)
        let protoVer = Int(bytes[4])
        let flags = bytes[5]
        let segId = Int(self.readUInt16BE(bytes, at: 6))
        let seq = Int64(self.readUInt32BE(bytes, at: 8))
        let segEpochSec = Int64(self.readUInt32BE(bytes, at: 12))
        let tzOffsetMin = Int(Int16(bitPattern: self.readUInt16BE(bytes, at: 16)))
        let relMs = Int64(self.readUInt32BE(bytes, at: 18))
        let rateKhz = Int(bytes[22])
        let payloadLen = Int(self.readUInt16BE(bytes, at: 24))
        let wireTag16 = self.readUInt16BE(bytes, at: 26)

        let actualPayloadLen = raw.count - self.headerSize
        let lenOk = payloadLen == actualPayloadLen
        let computedTag: UInt16? = lenOk ? self.fastTag16(raw, offset: self.headerSize, length: actualPayloadLen) : nil
        let payload = lenOk && actualPayloadLen > 0 ? Data(bytes[self.headerSize..<bytes.count]) : Data()

        return Slv3Slab(
            protoVer: protoVer,
            flags: flags,
            segId: segId,
            seq: seq,
            segEpochSec: segEpochSec,
            tzOffsetMin: tzOffsetMin,
            relMs: relMs,
            rateKhz: rateKhz,
            payloadLen: payloadLen,
            wireTag16: wireTag16,
            tagOk: lenOk && computedTag == wireTag16,
            payload: payload,
            madeWith: Int(bytes[23])
        )
    }

    static func encodeSlv3(
        flags: UInt8,
        segId: Int,
        seq: Int64,
        segEpochSec: Int64,
        tzOffsetMin: Int,
        relMs: Int64,
        payload: Data,
        protoVer: Int = GarminSlv3Protocol.protoVersion,
        rateKhz: Int = 16,
        madeWith: Int = GarminSlv3Protocol.madeBeforeMarks
    ) -> Data {
        var out = Data(count: self.headerSize + payload.count)
        let tag = self.fastTag16(payload, offset: 0, length: payload.count)
        out[0] = 0x53 // 'S'
        out[1] = 0x4C // 'L'
        out[2] = 0x56 // 'V'
        out[3] = 0x33 // '3'
        out[4] = UInt8(truncatingIfNeeded: protoVer)
        out[5] = flags
        self.writeUInt16BE(UInt16(truncatingIfNeeded: segId), into: &out, at: 6)
        self.writeUInt32BE(UInt32(truncatingIfNeeded: seq), into: &out, at: 8)
        self.writeUInt32BE(UInt32(truncatingIfNeeded: segEpochSec), into: &out, at: 12)
        self.writeUInt16BE(UInt16(bitPattern: Int16(truncatingIfNeeded: tzOffsetMin)), into: &out, at: 16)
        self.writeUInt32BE(UInt32(truncatingIfNeeded: relMs), into: &out, at: 18)
        out[22] = UInt8(truncatingIfNeeded: rateKhz)
        out[23] = UInt8(truncatingIfNeeded: madeWith)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: payload.count), into: &out, at: 24)
        self.writeUInt16BE(tag, into: &out, at: 26)
        if !payload.isEmpty {
            out.replaceSubrange(self.headerSize..<(self.headerSize + payload.count), with: payload)
        }
        return out
    }

    static func parseSlvs(_ raw: Data) -> SlvsStatus? {
        guard self.isSlvs(raw) else { return nil }
        let bytes = Array(raw)
        return SlvsStatus(
            protoVer: Int(bytes[4]),
            batPct: Int(bytes[5]),
            segId: Int(self.readUInt16BE(bytes, at: 6)),
            freeKb: Int(self.readUInt16BE(bytes, at: 8)),
            writeMaxMs: Int(self.readUInt16BE(bytes, at: 10)),
            droppedChunks: Int(self.readUInt16BE(bytes, at: 12)),
            bgWakeCount: Int(self.readUInt16BE(bytes, at: 14)),
            resetCount: Int(self.readUInt16BE(bytes, at: 16)),
            txErrs: Int(self.readUInt16BE(bytes, at: 18)),
            pendingSlabs: Int(self.readUInt16BE(bytes, at: 20)),
            statusFlags: bytes[22],
            lastEndReason: Int(bytes[23])
        )
    }

    static func encodeSlvs(
        protoVer: Int = GarminSlv3Protocol.protoVersion,
        batPct: Int = 100,
        segId: Int = 0,
        freeKb: Int = 4096,
        writeMaxMs: Int = 12,
        droppedChunks: Int = 0,
        bgWakeCount: Int = 0,
        resetCount: Int = 0,
        txErrs: Int = 0,
        pendingSlabs: Int = 0,
        statusFlags: UInt8 = 0,
        lastEndReason: Int = 0
    ) -> Data {
        var out = Data(count: self.statusSize)
        out[0] = 0x53 // 'S'
        out[1] = 0x4C // 'L'
        out[2] = 0x56 // 'V'
        out[3] = 0x53 // 'S'
        out[4] = UInt8(truncatingIfNeeded: protoVer)
        out[5] = UInt8(truncatingIfNeeded: batPct)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: segId), into: &out, at: 6)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: freeKb), into: &out, at: 8)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: writeMaxMs), into: &out, at: 10)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: droppedChunks), into: &out, at: 12)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: bgWakeCount), into: &out, at: 14)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: resetCount), into: &out, at: 16)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: txErrs), into: &out, at: 18)
        self.writeUInt16BE(UInt16(truncatingIfNeeded: pendingSlabs), into: &out, at: 20)
        out[22] = statusFlags
        out[23] = UInt8(truncatingIfNeeded: lastEndReason)
        return out
    }

    /// Builds the Connect IQ ACK dictionary `{"a": seq, "v": 1}` with optional `"z": [lat100, lon100]`.
    static func buildAckPayload(ackSeq: Int64, tzPointLatLon100: (Int, Int)? = nil) -> [String: Any] {
        var out: [String: Any] = [
            "a": Int(ackSeq),
            "v": self.protoVersion,
        ]
        if let tzPointLatLon100 {
            out["z"] = [tzPointLatLon100.0, tzPointLatLon100.1]
        }
        return out
    }

    /// Resolves the phone's system timezone representative point in hundredths of a degree using the
    /// bundled tzdb table (zero location APIs).
    static func systemTzPointLatLon100(zoneId: String = SunArcZonePoints.systemZoneId) -> (Int, Int)? {
        guard let point = SunArcZonePoints.point(for: zoneId) else { return nil }
        let lat100 = Int((point.latitude * 100.0).rounded())
        let lon100 = Int((point.longitude * 100.0).rounded())
        guard (-9000...9000).contains(lat100), (-18000...18000).contains(lon100) else { return nil }
        return (lat100, lon100)
    }

    /// Stamps journal `day` (`YYYYMMDD`) and `segment` (`HHMMSS_LEN`) strictly from the watch's
    /// recording clock and local UTC offset, never phone receipt time or phone timezone.
    static func watchLocalSegmentClock(
        segEpochSec: Int64,
        tzOffsetMin: Int,
        durationSec: Int,
        referenceTimeZone: TimeZone = .autoupdatingCurrent
    ) -> WatchSegmentClock {
        let clampedOffsetMin = min(max(tzOffsetMin, -12 * 60), 14 * 60)
        let offsetSeconds = clampedOffsetMin * 60
        let startDate = Date(timeIntervalSince1970: TimeInterval(segEpochSec))
        let fixedZone = TimeZone(secondsFromGMT: offsetSeconds) ?? TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = fixedZone
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: startDate)
        let dur = min(max(durationSec, 1), 3600)
        let day = String(
            format: "%04d%02d%02d",
            comps.year ?? 1970,
            comps.month ?? 1,
            comps.day ?? 1
        )
        let hhmmss = String(
            format: "%02d%02d%02d",
            comps.hour ?? 0,
            comps.minute ?? 0,
            comps.second ?? 0
        )

        let knownZones = Set(TimeZone.knownTimeZoneIdentifiers)
        let resolvedZoneId: String
        if knownZones.contains(referenceTimeZone.identifier),
           referenceTimeZone.secondsFromGMT(for: startDate) == offsetSeconds
        {
            resolvedZoneId = referenceTimeZone.identifier
        } else if offsetSeconds == 0 {
            resolvedZoneId = "UTC"
        } else if offsetSeconds % 3600 == 0 {
            let hours = offsetSeconds / 3600
            // POSIX Etc/GMT sign is inverted: UTC-7 is Etc/GMT+7, UTC+2 is Etc/GMT-2.
            let candidate = hours > 0 ? "Etc/GMT-\(hours)" : "Etc/GMT+\(-hours)"
            if let tz = TimeZone(identifier: candidate), tz.secondsFromGMT(for: startDate) == offsetSeconds {
                resolvedZoneId = candidate
            } else {
                resolvedZoneId = Self.isoOffsetString(offsetSeconds)
            }
        } else {
            resolvedZoneId = Self.isoOffsetString(offsetSeconds)
        }

        return WatchSegmentClock(
            day: day,
            segment: "\(hhmmss)_\(dur)",
            startedAt: startDate,
            durationSeconds: dur,
            zoneId: resolvedZoneId,
            utcOffsetSeconds: offsetSeconds
        )
    }

    /// Compares two raw SLV3 slabs canonically, ignoring only the volatile header flag bits (`0x1C`)
    /// that the watch may OR in memory on retransmission (`flagAckReq`, `flagMorePending`, `flagBgOrigin`).
    static func slabsCanonicallyEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count, lhs.count >= self.headerSize else { return false }
        return lhs.withUnsafeBytes { lBuf in
            rhs.withUnsafeBytes { rBuf in
                guard let lp = lBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let rp = rBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else {
                    return false
                }
                if memcmp(lp, rp, 5) != 0 { return false }
                if (lp[5] & self.canonicalFlagsKeepMask) != (rp[5] & self.canonicalFlagsKeepMask) { return false }
                return memcmp(lp + 6, rp + 6, lhs.count - 6) == 0
            }
        }
    }

    /// Computes a lowercase 64-hex SHA-256 over canonical SLV3 slab bytes (header byte 5 masked with `0xE3`).
    static func canonicalSlabSha256(_ raw: Data) -> String {
        guard raw.count >= self.headerSize else {
            return self.dataSha256Hex(raw)
        }
        var hasher = SHA256()
        raw.withUnsafeBytes { buf in
            guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: 5))
            var masked = base[5] & self.canonicalFlagsKeepMask
            withUnsafeBytes(of: &masked) { hasher.update(bufferPointer: $0) }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base + 6, count: buf.count - 6))
        }
        return self.hexDigest(hasher.finalize())
    }

    /// Computes a lowercase 64-hex SHA-256 over raw bytes.
    static func dataSha256Hex(_ data: Data) -> String {
        self.hexDigest(SHA256.hash(data: data))
    }

    private static func hexDigest(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Deterministic UUIDv5-style (SHA-256-truncated) identifier for a watch segment so re-commits after
    /// a crash remain idempotent. Pass `contentSha256` only when disambiguating a reused-ID payload conflict.
    static func deterministicSegmentID(
        deviceKey: String,
        segEpochSec: Int64,
        segId: Int,
        contentSha256: String? = nil
    ) -> UUID {
        let base = "garmin:\(deviceKey.lowercased()):\(segEpochSec):\(segId)"
        let input: String
        if let contentSha256 {
            input = "\(base):sha:\(contentSha256.lowercased())"
        } else {
            input = base
        }
        let digest = Array(SHA256.hash(data: Data(input.utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func isoOffsetString(_ offsetSeconds: Int) -> String {
        let sign = offsetSeconds < 0 ? "-" : "+"
        let absSeconds = abs(offsetSeconds)
        let hours = absSeconds / 3600
        let minutes = (absSeconds % 3600) / 60
        return String(format: "%@%02d:%02d", sign, hours, minutes)
    }

    private static func readUInt16BE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func writeUInt16BE(_ value: UInt16, into data: inout Data, at offset: Int) {
        data[offset] = UInt8((value >> 8) & 0xFF)
        data[offset + 1] = UInt8(value & 0xFF)
    }

    private static func writeUInt32BE(_ value: UInt32, into data: inout Data, at offset: Int) {
        data[offset] = UInt8((value >> 24) & 0xFF)
        data[offset + 1] = UInt8((value >> 16) & 0xFF)
        data[offset + 2] = UInt8((value >> 8) & 0xFF)
        data[offset + 3] = UInt8(value & 0xFF)
    }
}

nonisolated enum GarminLinkRoute: Equatable, Sendable {
    case activation
    case deviceSelectionCallback(URL)

    static func route(_ url: URL) -> GarminLinkRoute? {
        let scheme = url.scheme?.lowercased()
        let host = url.host?.lowercased()
        if scheme == "https",
           host == "go.solstone.app",
           url.path == "/garmin" || url.path == "/garmin/"
        {
            return .activation
        }
        if scheme == "solstone" {
            if host == "pair" || host == "oauth" || host == "observer" || host == "journal" || host == "social" {
                return nil
            }
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let queryItems = components.queryItems,
               queryItems.contains(where: { item in
                   let name = item.name.lowercased()
                   return name == "d0id" || name == "ciq" || name.hasPrefix("d0")
               })
            {
                return .deviceSelectionCallback(url)
            }
        }
        return nil
    }
}
