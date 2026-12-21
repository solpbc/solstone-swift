// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum GlowTypedWordKind: String, Codable, Hashable, Sendable, CaseIterable {
    case person
    case place
    case project
    case thing

    fileprivate var binaryTag: UInt8 {
        switch self {
        case .person: return 0
        case .place: return 1
        case .project: return 2
        case .thing: return 3
        }
    }

    fileprivate init?(binaryTag: UInt8) {
        switch binaryTag {
        case 0: self = .person
        case 1: self = .place
        case 2: self = .project
        case 3: self = .thing
        default: return nil
        }
    }
}

nonisolated struct GlowTypedWord: Equatable, Hashable, Sendable {
    let word: String
    let kind: GlowTypedWordKind
    let display: String
    let photo: Data?

    init(word: String, kind: GlowTypedWordKind, display: String, photo: Data? = nil) {
        self.word = word
        self.kind = kind
        self.display = display
        self.photo = photo
    }
}

nonisolated struct GlowTypedWordsPayload: Equatable, Sendable {
    static let maxHTTPBodyBytes = 256 * 1024
    static let maxBinaryBytes = 256 * 1024
    static let maxWords = 256
    static let maxWordUTF16Length = 48
    static let maxPhotoCount = 24
    static let maxPhotoBytes = 8_192

    let v: Int
    let rev: String
    let words: [GlowTypedWord]

    private nonisolated struct WireWord: Decodable {
        let word: String
        let kind: GlowTypedWordKind
        let display: String
        let photo: String?
    }

    private nonisolated struct WireResponse: Decodable {
        let v: Int
        let rev: String
        let words: [WireWord]
    }

    init(v: Int = 1, rev: String, words: [GlowTypedWord]) throws {
        try Self.validate(v: v, rev: rev, words: words)
        self.v = v
        self.rev = rev
        self.words = words
    }

    init(jsonBytes: Data) throws {
        guard jsonBytes.count <= Self.maxHTTPBodyBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        let decoded: WireResponse
        do {
            decoded = try JSONDecoder().decode(WireResponse.self, from: jsonBytes)
        } catch {
            throw URLError(.cannotParseResponse)
        }
        var parsedWords: [GlowTypedWord] = []
        parsedWords.reserveCapacity(decoded.words.count)
        for item in decoded.words {
            let photoData: Data?
            if let encodedPhoto = item.photo {
                guard let raw = Data(base64Encoded: encodedPhoto) else {
                    throw URLError(.cannotParseResponse)
                }
                photoData = raw
            } else {
                photoData = nil
            }
            parsedWords.append(GlowTypedWord(
                word: item.word,
                kind: item.kind,
                display: item.display,
                photo: photoData
            ))
        }
        try self.init(v: decoded.v, rev: decoded.rev, words: parsedWords)
    }

    static func isValidRevision(_ rev: String) -> Bool {
        let bytes = Array(rev.utf8)
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func isValidJPEG(_ data: Data) -> Bool {
        data.count >= 2 && data.count <= Self.maxPhotoBytes && data[0] == 0xFF && data[1] == 0xD8
    }

    static func isValidToken(_ value: String) -> Bool {
        guard (1...Self.maxWordUTF16Length).contains(value.utf16.count),
              value.trimmingCharacters(in: .whitespacesAndNewlines) == value,
              !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return false }
        return true
    }

    static func validate(v: Int, rev: String, words: [GlowTypedWord]) throws {
        guard v == 1, Self.isValidRevision(rev), words.count <= Self.maxWords else {
            throw URLError(.cannotParseResponse)
        }
        var seen: Set<String> = []
        seen.reserveCapacity(words.count)
        var photoCount = 0
        for entry in words {
            guard Self.isValidToken(entry.word),
                  entry.word.lowercased() == entry.word,
                  Self.isValidToken(entry.display),
                  entry.display.lowercased() == entry.word,
                  seen.insert(entry.word).inserted
            else {
                throw URLError(.cannotParseResponse)
            }
            if let photo = entry.photo {
                guard entry.kind == .person, Self.isValidJPEG(photo) else {
                    throw URLError(.cannotParseResponse)
                }
                photoCount += 1
                guard photoCount <= Self.maxPhotoCount else {
                    throw URLError(.cannotParseResponse)
                }
            }
        }
    }
}

nonisolated enum GlowTypedWordsBinaryCodec {
    private static let magic: [UInt8] = [0x53, 0x47, 0x57, 0x31] // "SGW1"
    private static let formatVersion: UInt8 = 1
    private static let flagClear: UInt8 = 0x01

    nonisolated enum Decoded: Equatable, Sendable {
        case clear
        case snapshot(GlowTypedWordsPayload)
    }

    static func encodeClear() -> Data {
        var data = Data(capacity: 6)
        data.append(contentsOf: Self.magic)
        data.append(Self.formatVersion)
        data.append(Self.flagClear)
        return data
    }

    static func encode(_ payload: GlowTypedWordsPayload) throws -> Data {
        try GlowTypedWordsPayload.validate(v: payload.v, rev: payload.rev, words: payload.words)
        var data = Data()
        data.append(contentsOf: Self.magic)
        data.append(Self.formatVersion)
        data.append(0)
        try Self.appendLengthPrefixedUTF8(payload.rev, to: &data)
        guard payload.words.count <= Int(UInt16.max) else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        Self.appendUInt16BE(UInt16(payload.words.count), to: &data)
        for item in payload.words {
            data.append(item.kind.binaryTag)
            try Self.appendLengthPrefixedUTF8(item.word, to: &data)
            try Self.appendLengthPrefixedUTF8(item.display, to: &data)
            if let photo = item.photo {
                guard photo.count <= Int(UInt16.max) else {
                    throw URLError(.dataLengthExceedsMaximum)
                }
                Self.appendUInt16BE(UInt16(photo.count), to: &data)
                data.append(photo)
            } else {
                Self.appendUInt16BE(0, to: &data)
            }
            if data.count > GlowTypedWordsPayload.maxBinaryBytes {
                throw URLError(.dataLengthExceedsMaximum)
            }
        }
        guard data.count <= GlowTypedWordsPayload.maxBinaryBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        return data
    }

    static func decode(_ data: Data) throws -> Decoded {
        guard data.count <= GlowTypedWordsPayload.maxBinaryBytes, data.count >= 6 else {
            throw URLError(.cannotParseResponse)
        }
        let bytes = Array(data)
        guard bytes[0] == Self.magic[0],
              bytes[1] == Self.magic[1],
              bytes[2] == Self.magic[2],
              bytes[3] == Self.magic[3],
              bytes[4] == Self.formatVersion
        else {
            throw URLError(.cannotParseResponse)
        }
        let flags = bytes[5]
        if flags == Self.flagClear {
            guard bytes.count == 6 else { throw URLError(.cannotParseResponse) }
            return .clear
        }
        guard flags == 0 else { throw URLError(.cannotParseResponse) }

        var cursor = 6
        let rev = try Self.readLengthPrefixedUTF8(from: bytes, cursor: &cursor)
        let wordCount = Int(try Self.readUInt16BE(from: bytes, cursor: &cursor))
        guard wordCount <= GlowTypedWordsPayload.maxWords else {
            throw URLError(.cannotParseResponse)
        }
        var words: [GlowTypedWord] = []
        words.reserveCapacity(wordCount)
        for _ in 0..<wordCount {
            guard cursor < bytes.count, let kind = GlowTypedWordKind(binaryTag: bytes[cursor]) else {
                throw URLError(.cannotParseResponse)
            }
            cursor += 1
            let word = try Self.readLengthPrefixedUTF8(from: bytes, cursor: &cursor)
            let display = try Self.readLengthPrefixedUTF8(from: bytes, cursor: &cursor)
            let photoLength = Int(try Self.readUInt16BE(from: bytes, cursor: &cursor))
            let photo: Data?
            if photoLength == 0 {
                photo = nil
            } else {
                guard photoLength <= GlowTypedWordsPayload.maxPhotoBytes,
                      cursor <= bytes.count - photoLength
                else {
                    throw URLError(.cannotParseResponse)
                }
                photo = Data(bytes[cursor..<(cursor + photoLength)])
                cursor += photoLength
            }
            words.append(GlowTypedWord(word: word, kind: kind, display: display, photo: photo))
        }
        guard cursor == bytes.count else {
            throw URLError(.cannotParseResponse)
        }
        return .snapshot(try GlowTypedWordsPayload(v: 1, rev: rev, words: words))
    }

    private static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendLengthPrefixedUTF8(_ value: String, to data: inout Data) throws {
        let utf8 = Array(value.utf8)
        guard utf8.count <= Int(UInt16.max) else { throw URLError(.cannotParseResponse) }
        Self.appendUInt16BE(UInt16(utf8.count), to: &data)
        data.append(contentsOf: utf8)
    }

    private static func readUInt16BE(from bytes: [UInt8], cursor: inout Int) throws -> UInt16 {
        guard cursor <= bytes.count - 2 else { throw URLError(.cannotParseResponse) }
        let value = (UInt16(bytes[cursor]) << 8) | UInt16(bytes[cursor + 1])
        cursor += 2
        return value
    }

    private static func readLengthPrefixedUTF8(from bytes: [UInt8], cursor: inout Int) throws -> String {
        let length = Int(try Self.readUInt16BE(from: bytes, cursor: &cursor))
        guard cursor <= bytes.count - length else { throw URLError(.cannotParseResponse) }
        let slice = bytes[cursor..<(cursor + length)]
        cursor += length
        guard let string = String(bytes: slice, encoding: .utf8) else {
            throw URLError(.cannotParseResponse)
        }
        return string
    }
}
