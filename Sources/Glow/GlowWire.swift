// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation

nonisolated enum GlowWire {
    static let root = "/app/devices/ingest/glow"
    static let maxItem = 2 * 1024 * 1024
    static let maxBody = 4 * 1024 * 1024

    nonisolated enum Kind: String, Codable, Sendable { case voice, front, rear, writing }
    nonisolated struct Item: Codable, Sendable {
        let kind: Kind
        let at_ms: Int?
        let data: Data
    }
    nonisolated struct Part: Encodable {
        let v = 1
        let source = "glow"
        let id: String
        let index: Int
        let items: [Item]
    }
    nonisolated struct Writing: Codable {
        let typing_ms: [[Int]]
        let text: String
    }
    nonisolated struct Finish: Encodable {
        let v = 1
        let source = "glow"
        let owner = true
        let id: String
        let opened_at: String
        let duration_ms: Int
        let parts: Int
        let parts_sha256: String
    }
    nonisolated struct Receipt: Decodable {
        let id: String
        let index: Int?
        let sha256: String
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func allows(duration: Int, media: Bool, text: String) -> Bool {
        !text.isEmpty || (media && duration >= 3000)
    }

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func received(_ result: TransferHTTPResult, id: UUID, index: Int?, digest: String) -> Bool {
        guard result.issue == nil, !result.loopbackRefused, result.statusCode == 200 || result.statusCode == 201,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: result.data) else { return false }
        return receipt.id == id.uuidString.lowercased() && receipt.index == index && receipt.sha256 == digest
    }

    static func wav(pcm: Data, offset: Int? = 0) throws -> Data {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= 60 * 32000 else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        var wave = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
        }
        put(UInt32(pcm.count + (offset == nil ? 36 : 64)))
        wave.append(Data("WAVEfmt ".utf8))
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(1))
        put(UInt32(16000))
        put(UInt32(32000))
        put(UInt16(2))
        put(UInt16(16))
        wave.append(Data("data".utf8))
        put(UInt32(pcm.count))
        wave.append(pcm)
        guard let offset else { return wave }
        wave.append(contentsOf: "LIST".utf8)
        put(UInt32(20))
        wave.append(contentsOf: "glw1samp".utf8)
        put(UInt32(8))
        put(UInt64(offset))
        return wave
    }

    nonisolated struct Builder {
        let id: UUID
        let directory: URL
        private(set) var parts: [TransferPayloadPartDescriptor] = []
        private(set) var files: [String: URL] = [:]
        private var hash = SHA256()
        private var items: [Item] = []
        private var estimated = 0

        init(id: UUID, directory: URL) {
            self.id = id
            self.directory = directory
        }

        mutating func append(_ item: Item) throws {
            guard !item.data.isEmpty, item.data.count <= GlowWire.maxItem,
                  (item.kind == .writing) == (item.at_ms == nil) else { throw URLError(.badServerResponse) }
            let size = ((item.data.count + 2) / 3) * 4 + 128
            if self.estimated + size + 256 > GlowWire.maxBody || self.items.count == 64 { try self.flush() }
            self.estimated += size
            self.items.append(item)
        }

        mutating func append(_ writing: Writing) throws {
            let bytes = try GlowWire.encode(writing)
            for start in stride(from: 0, to: bytes.count, by: GlowWire.maxItem) {
                try self.append(Item(kind: .writing, at_ms: nil, data: bytes.subdata(in: start..<min(bytes.count, start + GlowWire.maxItem))))
            }
        }

        private mutating func write(_ bytes: Data, name: String) throws {
            guard bytes.count <= GlowWire.maxBody else { throw URLError(.dataLengthExceedsMaximum) }
            var url = self.directory.appendingPathComponent(name)
            try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try url.setResourceValues(flags)
            self.files[name] = url
            self.parts.append(TransferPayloadPartDescriptor(
                partID: name, kind: .file, relativePath: name, filename: name, contentType: "application/json",
                byteCount: bytes.count, contentHash: GlowWire.digest(bytes)
            ))
        }

        private mutating func flush() throws {
            guard !self.items.isEmpty else { return }
            let part = Part(id: self.id.uuidString.lowercased(), index: self.parts.count, items: self.items)
            let bytes = try GlowWire.encode(part)
            self.hash.update(data: Data(SHA256.hash(data: bytes)))
            try self.write(bytes, name: "part-\(part.index).json")
            self.items.removeAll()
            self.estimated = 0
        }

        mutating func finish(opened: Date, timestamp: String, duration: Int) throws -> TransferManifest {
            try self.flush()
            guard !self.parts.isEmpty else { throw URLError(.zeroByteResource) }
            let finish = Finish(id: self.id.uuidString.lowercased(), opened_at: timestamp, duration_ms: duration,
                                parts: self.parts.count, parts_sha256: self.hash.finalize().map { String(format: "%02x", $0) }.joined())
            try self.write(GlowWire.encode(finish), name: "finish.json")
            return TransferManifest(
                itemID: self.id, source: "glow", createdAt: opened,
                priority: TransferPriorityInputs(sourceKey: "glow"), payloadParts: self.parts,
                endpoint: TransferEndpointDescriptor(destinationKind: .glow, path: GlowWire.root)
            )
        }
    }
}
