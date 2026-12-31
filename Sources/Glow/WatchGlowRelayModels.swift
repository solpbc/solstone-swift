// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation

nonisolated enum WatchGlowRelayID {
    /// The same id for the same seed, so what is made or sent again keeps the id it had.
    static func uuidv4(seed: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

nonisolated enum WatchGlowRelayKind {
    static let metadataKey = "kind"
    static let glowWords = "glow_words"
    static let note = "watch_glow_note"
    static let voice = "watch_glow_voice"
    static let seal = "watch_glow_seal"
    static let watchToPhonePrefix = "watch_glow_"

    static func isWatchToPhoneGlowKind(_ kind: String?) -> Bool {
        guard let kind else { return false }
        return kind == Self.note || kind == Self.voice || kind == Self.seal
    }
}

nonisolated enum WatchGlowACK {
    static let typeKey = "type"
    static let idKey = "id"
    static let type = "watch_glow_ack"

    static func userInfo(id: String) -> [String: Any] {
        [
            Self.typeKey: Self.type,
            Self.idKey: id,
        ]
    }

    static func decodeID(from userInfo: [String: Any]) -> String? {
        guard userInfo[Self.typeKey] as? String == Self.type,
              let id = userInfo[Self.idKey] as? String,
              WatchGlowRelayValidator.isValidLowercaseUUIDv4(id)
        else { return nil }
        return id
    }
}

nonisolated enum WatchGlowTappedCategory: String, Codable, Hashable, Sendable, CaseIterable {
    case feel
    case body
    case moment
    case mind
}

nonisolated struct WatchGlowTappedWord: Codable, Equatable, Hashable, Sendable {
    let kind: GlowTypedWordKind
    let value: String
}

nonisolated struct WatchGlowTappedNoteEnvelope: Codable, Equatable, Sendable {
    let v: Int
    let id: String
    let sessionID: String
    let windowIndex: Int
    let openedAt: String
    let tappedAt: String
    let atMs: Int
    let text: String
    let category: WatchGlowTappedCategory
    let parts: [String]
    let word: WatchGlowTappedWord?
    let viaRecent: Bool

    enum CodingKeys: String, CodingKey {
        case v
        case id
        case sessionID = "session_id"
        case windowIndex = "window_index"
        case openedAt = "opened_at"
        case tappedAt = "tapped_at"
        case atMs = "at_ms"
        case text
        case category
        case parts
        case word
        case viaRecent = "via_recent"
    }

    init(
        v: Int = 1,
        id: String,
        sessionID: String,
        windowIndex: Int,
        openedAt: String,
        tappedAt: String,
        atMs: Int,
        text: String,
        category: WatchGlowTappedCategory,
        parts: [String],
        word: WatchGlowTappedWord? = nil,
        viaRecent: Bool = false
    ) {
        self.v = v
        self.id = id
        self.sessionID = sessionID
        self.windowIndex = windowIndex
        self.openedAt = openedAt
        self.tappedAt = tappedAt
        self.atMs = atMs
        self.text = text
        self.category = category
        self.parts = parts
        self.word = word
        self.viaRecent = viaRecent
    }
}

nonisolated struct WatchGlowVoiceClipMeta: Codable, Equatable, Sendable {
    let v: Int
    let id: String
    let sessionID: String
    let windowIndex: Int
    let openedAt: String
    let atMs: Int
    let sampleOffset: Int
    let durationMs: Int
    let byteCount: Int

    enum CodingKeys: String, CodingKey {
        case v
        case id
        case sessionID = "session_id"
        case windowIndex = "window_index"
        case openedAt = "opened_at"
        case atMs = "at_ms"
        case sampleOffset = "sample_offset"
        case durationMs = "duration_ms"
        case byteCount = "byte_count"
    }

    init(
        v: Int = 1,
        id: String,
        sessionID: String,
        windowIndex: Int,
        openedAt: String,
        atMs: Int,
        sampleOffset: Int,
        durationMs: Int,
        byteCount: Int
    ) {
        self.v = v
        self.id = id
        self.sessionID = sessionID
        self.windowIndex = windowIndex
        self.openedAt = openedAt
        self.atMs = atMs
        self.sampleOffset = sampleOffset
        self.durationMs = durationMs
        self.byteCount = byteCount
    }
}

nonisolated struct WatchGlowVoiceClipEnvelope: Equatable, Sendable {
    let meta: WatchGlowVoiceClipMeta
    let wavData: Data
}

nonisolated struct WatchGlowSessionSeal: Codable, Equatable, Sendable {
    let v: Int
    let id: String
    let sessionID: String
    let windowIndex: Int
    let isFinal: Bool
    let openedAt: String
    let closedAt: String
    let durationMs: Int
    let expectedNoteIDs: [String]
    let expectedClipIDs: [String]
    let hasVoice: Bool

    enum CodingKeys: String, CodingKey {
        case v
        case id
        case sessionID = "session_id"
        case windowIndex = "window_index"
        case isFinal = "is_final"
        case openedAt = "opened_at"
        case closedAt = "closed_at"
        case durationMs = "duration_ms"
        case expectedNoteIDs = "expected_note_ids"
        case expectedClipIDs = "expected_clip_ids"
        case hasVoice = "has_voice"
    }

    init(
        v: Int = 1,
        id: String,
        sessionID: String,
        windowIndex: Int,
        isFinal: Bool,
        openedAt: String,
        closedAt: String,
        durationMs: Int,
        expectedNoteIDs: [String],
        expectedClipIDs: [String],
        hasVoice: Bool
    ) {
        self.v = v
        self.id = id
        self.sessionID = sessionID
        self.windowIndex = windowIndex
        self.isFinal = isFinal
        self.openedAt = openedAt
        self.closedAt = closedAt
        self.durationMs = durationMs
        self.expectedNoteIDs = expectedNoteIDs
        self.expectedClipIDs = expectedClipIDs
        self.hasVoice = hasVoice
    }
}

nonisolated enum WatchGlowVoiceClipCodec {
    private static let magic: [UInt8] = [0x53, 0x47, 0x56, 0x31] // "SGV1"
    static let maxHeaderJSONBytes = 4_096
    static let maxEnvelopeBytes = 2 * 1024 * 1024

    static func encode(meta: WatchGlowVoiceClipMeta, wavData: Data) throws -> Data {
        try WatchGlowRelayValidator.validateVoice(meta: meta, wavData: wavData)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let metaBytes = try encoder.encode(meta)
        guard metaBytes.count <= Self.maxHeaderJSONBytes else {
            throw WatchGlowRelayValidationError.oversizedPayload
        }
        let total = 8 + metaBytes.count + wavData.count
        guard total <= Self.maxEnvelopeBytes else {
            throw WatchGlowRelayValidationError.oversizedPayload
        }
        var data = Data(capacity: total)
        data.append(contentsOf: Self.magic)
        let length = UInt32(metaBytes.count)
        data.append(UInt8((length >> 24) & 0xFF))
        data.append(UInt8((length >> 16) & 0xFF))
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(metaBytes)
        data.append(wavData)
        return data
    }

    static func decode(_ data: Data) throws -> WatchGlowVoiceClipEnvelope {
        guard data.count >= 8, data.count <= Self.maxEnvelopeBytes else {
            throw WatchGlowRelayValidationError.invalidVoiceEnvelope
        }
        let header = Array(data.prefix(8))
        guard header[0] == Self.magic[0],
              header[1] == Self.magic[1],
              header[2] == Self.magic[2],
              header[3] == Self.magic[3]
        else {
            throw WatchGlowRelayValidationError.invalidVoiceEnvelope
        }
        let metaLen = Int(
            (UInt32(header[4]) << 24)
                | (UInt32(header[5]) << 16)
                | (UInt32(header[6]) << 8)
                | UInt32(header[7])
        )
        guard metaLen > 0, metaLen <= Self.maxHeaderJSONBytes, 8 + metaLen < data.count else {
            throw WatchGlowRelayValidationError.invalidVoiceEnvelope
        }
        let metaSlice = data.subdata(in: 8..<(8 + metaLen))
        let wavSlice = data.subdata(in: (8 + metaLen)..<data.count)
        let meta: WatchGlowVoiceClipMeta
        do {
            meta = try JSONDecoder().decode(WatchGlowVoiceClipMeta.self, from: metaSlice)
        } catch {
            throw WatchGlowRelayValidationError.invalidVoiceEnvelope
        }
        try WatchGlowRelayValidator.validateVoice(meta: meta, wavData: wavSlice)
        return WatchGlowVoiceClipEnvelope(meta: meta, wavData: wavSlice)
    }
}

nonisolated enum WatchGlowRelayValidationError: Error, Equatable, Sendable {
    case invalidVersion
    case invalidIdentifier
    case invalidTimestamp
    case invalidWindowIndex
    case invalidTiming
    case invalidText
    case invalidParts
    case invalidWord
    case invalidVoiceEnvelope
    case invalidWAVData
    case invalidExpectedIDs
    case oversizedPayload
}

nonisolated enum WatchGlowRelayValidator {
    static let maxWindowDurationMs = 300_000
    static let maxNoteEnvelopeBytes = 16_384
    static let maxSealEnvelopeBytes = 65_536
    static let maxNotesPerWindow = 256
    static let maxClipsPerWindow = 64
    static let maxTextUTF16Length = 256
    static let maxPartsCount = 8
    static let maxPartUTF16Length = 96
    static let maxWordValueUTF16Length = 64

    static func timestampString(from date: Date, zone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSxxx"
        return formatter.string(from: date)
    }

    static func parseTimestamp(_ value: String) -> Date? {
        let bytes = Array(value.utf8)
        // Expected: YYYY-MM-DDTHH:MM:SS.SSS±HH:MM (29 bytes) or YYYY-MM-DDTHH:MM:SS.SSSZ (24 bytes)
        guard bytes.count == 29 || bytes.count == 24 else { return nil }
        guard bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
              bytes[13] == 58, bytes[16] == 58, bytes[19] == 46
        else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }

    /// Strict lowercase RFC 4122 UUIDv4 validation matching the journal ingest wire contract.
    static func isValidLowercaseUUIDv4(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == 45 else { return false }
            } else {
                let isDigit = byte >= 48 && byte <= 57
                let isLowerHex = byte >= 97 && byte <= 102
                guard isDigit || isLowerHex else { return false }
            }
        }
        // Version nibble '4' at index 14; variant nibble in {'8','9','a','b'} at index 19.
        guard bytes[14] == 52 else { return false }
        let variant = bytes[19]
        return variant == 56 || variant == 57 || variant == 97 || variant == 98
    }

    private static func isValidString(_ value: String, maxUTF16: Int) -> Bool {
        guard (1...maxUTF16).contains(value.utf16.count),
              value.trimmingCharacters(in: .whitespacesAndNewlines) == value,
              !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        return true
    }

    static func validateNote(_ note: WatchGlowTappedNoteEnvelope) throws {
        guard note.v == 1 else { throw WatchGlowRelayValidationError.invalidVersion }
        guard Self.isValidLowercaseUUIDv4(note.id),
              Self.isValidLowercaseUUIDv4(note.sessionID)
        else { throw WatchGlowRelayValidationError.invalidIdentifier }
        guard note.windowIndex >= 0 else { throw WatchGlowRelayValidationError.invalidWindowIndex }
        guard Self.parseTimestamp(note.openedAt) != nil,
              Self.parseTimestamp(note.tappedAt) != nil
        else { throw WatchGlowRelayValidationError.invalidTimestamp }
        guard (0...Self.maxWindowDurationMs).contains(note.atMs) else {
            throw WatchGlowRelayValidationError.invalidTiming
        }
        guard Self.isValidString(note.text, maxUTF16: Self.maxTextUTF16Length) else {
            throw WatchGlowRelayValidationError.invalidText
        }
        guard (1...Self.maxPartsCount).contains(note.parts.count),
              note.parts.first == note.category.rawValue,
              note.parts.allSatisfy({ Self.isValidString($0, maxUTF16: Self.maxPartUTF16Length) })
        else { throw WatchGlowRelayValidationError.invalidParts }
        if let word = note.word {
            guard Self.isValidString(word.value, maxUTF16: Self.maxWordValueUTF16Length) else {
                throw WatchGlowRelayValidationError.invalidWord
            }
        }
    }

    static func validateNoteData(_ data: Data) throws -> WatchGlowTappedNoteEnvelope {
        guard !data.isEmpty, data.count <= Self.maxNoteEnvelopeBytes else {
            throw WatchGlowRelayValidationError.oversizedPayload
        }
        let note: WatchGlowTappedNoteEnvelope
        do {
            note = try JSONDecoder().decode(WatchGlowTappedNoteEnvelope.self, from: data)
        } catch {
            throw WatchGlowRelayValidationError.invalidText
        }
        try Self.validateNote(note)
        return note
    }

    static func validateVoice(meta: WatchGlowVoiceClipMeta, wavData: Data) throws {
        guard meta.v == 1 else { throw WatchGlowRelayValidationError.invalidVersion }
        guard Self.isValidLowercaseUUIDv4(meta.id),
              Self.isValidLowercaseUUIDv4(meta.sessionID)
        else { throw WatchGlowRelayValidationError.invalidIdentifier }
        guard meta.windowIndex >= 0 else { throw WatchGlowRelayValidationError.invalidWindowIndex }
        guard Self.parseTimestamp(meta.openedAt) != nil else {
            throw WatchGlowRelayValidationError.invalidTimestamp
        }
        guard meta.atMs >= 0,
              meta.sampleOffset >= 0,
              meta.durationMs > 0,
              meta.atMs + meta.durationMs <= Self.maxWindowDurationMs,
              meta.byteCount == wavData.count
        else { throw WatchGlowRelayValidationError.invalidTiming }
        let inspected: GlowWAVCodec.InspectedWAV
        do {
            inspected = try GlowWAVCodec.inspect(wavData)
        } catch {
            throw WatchGlowRelayValidationError.invalidWAVData
        }
        guard inspected.sampleOffset == meta.sampleOffset else {
            throw WatchGlowRelayValidationError.invalidWAVData
        }
        let exactDurationMs = (inspected.sampleCount + 15) / 16
        guard meta.durationMs >= inspected.sampleCount / 16, meta.durationMs <= exactDurationMs + 1 else {
            throw WatchGlowRelayValidationError.invalidTiming
        }
    }

    static func validateSeal(_ seal: WatchGlowSessionSeal) throws {
        guard seal.v == 1 else { throw WatchGlowRelayValidationError.invalidVersion }
        guard Self.isValidLowercaseUUIDv4(seal.id),
              Self.isValidLowercaseUUIDv4(seal.sessionID)
        else { throw WatchGlowRelayValidationError.invalidIdentifier }
        guard seal.windowIndex >= 0 else { throw WatchGlowRelayValidationError.invalidWindowIndex }
        guard Self.parseTimestamp(seal.openedAt) != nil,
              Self.parseTimestamp(seal.closedAt) != nil
        else { throw WatchGlowRelayValidationError.invalidTimestamp }
        guard (0...Self.maxWindowDurationMs).contains(seal.durationMs) else {
            throw WatchGlowRelayValidationError.invalidTiming
        }
        guard seal.expectedNoteIDs.count <= Self.maxNotesPerWindow,
              seal.expectedClipIDs.count <= Self.maxClipsPerWindow,
              Set(seal.expectedNoteIDs).count == seal.expectedNoteIDs.count,
              Set(seal.expectedClipIDs).count == seal.expectedClipIDs.count,
              seal.expectedNoteIDs.allSatisfy(Self.isValidLowercaseUUIDv4),
              seal.expectedClipIDs.allSatisfy(Self.isValidLowercaseUUIDv4)
        else { throw WatchGlowRelayValidationError.invalidExpectedIDs }
    }

    static func validateSealData(_ data: Data) throws -> WatchGlowSessionSeal {
        guard !data.isEmpty, data.count <= Self.maxSealEnvelopeBytes else {
            throw WatchGlowRelayValidationError.oversizedPayload
        }
        let seal: WatchGlowSessionSeal
        do {
            seal = try JSONDecoder().decode(WatchGlowSessionSeal.self, from: data)
        } catch {
            throw WatchGlowRelayValidationError.invalidVersion
        }
        try Self.validateSeal(seal)
        return seal
    }
}
