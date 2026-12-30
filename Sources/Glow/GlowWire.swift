// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation

nonisolated enum GlowWire {
    static let root = "/app/devices/ingest/glow"
    static let opus = "opus"
    static let maxItem = 2 * 1024 * 1024
    static let maxBody = 4 * 1024 * 1024
    static let maxNotesBytes = 256 * 1024

    nonisolated enum Kind: String, Codable, Sendable { case voice, front, rear, writing, notes }
    nonisolated enum Device: String, Codable, Sendable { case watch }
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
        let device: Device?

        init(
            id: String,
            opened_at: String,
            duration_ms: Int,
            parts: Int,
            parts_sha256: String,
            device: Device? = nil
        ) {
            self.id = id
            self.opened_at = opened_at
            self.duration_ms = duration_ms
            self.parts = parts
            self.parts_sha256 = parts_sha256
            self.device = device
        }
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

    static func allows(duration: Int, media: Bool, text: String, hasNotes: Bool = false) -> Bool {
        !text.isEmpty || hasNotes || (media && duration >= 3000)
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
        try GlowWAVCodec.encode(pcm: pcm, sampleOffset: offset)
    }

    nonisolated struct Builder {
        let id: UUID
        let directory: URL
        private(set) var parts: [TransferPayloadPartDescriptor] = []
        private(set) var files: [String: URL] = [:]
        private var hash = SHA256()
        private var items: [Item] = []
        private var estimated = 0
        private var hasFrontOrRear = false
        private var hasWriting = false
        private var hasNotes = false
        private var notesBytes = 0

        init(id: UUID, directory: URL) {
            self.id = id
            self.directory = directory
        }

        mutating func append(_ item: Item) throws {
            let isUntimedText = item.kind == .writing || item.kind == .notes
            guard !item.data.isEmpty, item.data.count <= GlowWire.maxItem,
                  isUntimedText == (item.at_ms == nil) else { throw URLError(.badServerResponse) }
            switch item.kind {
            case .voice:
                guard !self.hasWriting, !self.hasNotes else { throw URLError(.badServerResponse) }
            case .front, .rear:
                guard !self.hasWriting, !self.hasNotes else { throw URLError(.badServerResponse) }
                self.hasFrontOrRear = true
            case .writing:
                guard !self.hasNotes else { throw URLError(.badServerResponse) }
                self.hasWriting = true
            case .notes:
                guard !self.hasWriting else { throw URLError(.badServerResponse) }
                guard self.notesBytes + item.data.count <= GlowWire.maxNotesBytes else {
                    throw URLError(.dataLengthExceedsMaximum)
                }
                self.notesBytes += item.data.count
                self.hasNotes = true
            }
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

        mutating func appendNotes(_ jsonlBytes: Data) throws {
            guard !jsonlBytes.isEmpty,
                  self.notesBytes + jsonlBytes.count <= GlowWire.maxNotesBytes
            else {
                throw URLError(.dataLengthExceedsMaximum)
            }
            for start in stride(from: 0, to: jsonlBytes.count, by: GlowWire.maxItem) {
                try self.append(Item(
                    kind: .notes,
                    at_ms: nil,
                    data: jsonlBytes.subdata(in: start..<min(jsonlBytes.count, start + GlowWire.maxItem))
                ))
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

        mutating func finish(
            opened: Date,
            timestamp: String,
            duration: Int,
            device: Device? = nil
        ) throws -> TransferManifest {
            if device == .watch {
                guard !self.hasFrontOrRear, !self.hasWriting else {
                    throw URLError(.badServerResponse)
                }
            } else {
                guard !self.hasNotes else {
                    throw URLError(.badServerResponse)
                }
            }
            try self.flush()
            guard !self.parts.isEmpty else { throw URLError(.zeroByteResource) }
            let finish = Finish(
                id: self.id.uuidString.lowercased(),
                opened_at: timestamp,
                duration_ms: duration,
                parts: self.parts.count,
                parts_sha256: self.hash.finalize().map { String(format: "%02x", $0) }.joined(),
                device: device
            )
            try self.write(GlowWire.encode(finish), name: "finish.json")
            var meta: [String: JSONValue] = [:]
            if let device {
                meta["device"] = .string(device.rawValue)
            }
            return TransferManifest(
                itemID: self.id,
                source: "glow",
                createdAt: opened,
                priority: TransferPriorityInputs(sourceKey: "glow"),
                payloadParts: self.parts,
                endpoint: TransferEndpointDescriptor(destinationKind: .glow, path: GlowWire.root),
                meta: .object(meta)
            )
        }
    }
}
