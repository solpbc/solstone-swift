// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation

nonisolated enum GlowScene: String, Codable, CaseIterable, Sendable {
    case stars, garden

    // The journal confirms the scene version. Execute only app resources.
    func bundledBytes() throws -> Data {
        guard let url = Bundle.main.url(forResource: self.rawValue, withExtension: "glow", subdirectory: "GlowScenes")
        else { throw TileHostError.manifestCIDMismatch }
        return try Data(contentsOf: url)
    }

    func checkedPackage(_ response: Data) throws -> TilePackage {
        let data = try self.bundledBytes()
        guard data == response else { throw TileHostError.manifestCIDMismatch }
        return try self.package(data)
    }

    func package(_ data: Data) throws -> TilePackage {
        let index = try JSONDecoder().decode(Index.self, from: Data(self.index.utf8))
        guard data.count == (self == .stars ? 57981 : 77970), Data(SHA256.hash(data: data)) == index.sha else { throw TileHostError.manifestCIDMismatch }
        let entries = index.assets.map { TileResource(path: $0.path, cid: $0.cid, mime: $0.mime) }
        return try TilePackage(entries: entries, manifestCID: index.root) { cid in
            guard let entry = index.assets.first(where: { $0.cid == cid }),
                  entry.offset >= 0, entry.size >= 0, entry.size <= data.count,
                  entry.offset <= data.count - entry.size else { throw TileHostError.manifestCIDMismatch }
            return data.subdata(in: entry.offset..<(entry.offset + entry.size))
        }
    }

    private nonisolated struct Index: Decodable {
        nonisolated struct Entry: Decodable {
            let path, mime: String
            let offset, size: Int
            let cid: Data
        }
        let sha, root: Data
        let assets: [Entry]
    }

    private var index: String {
        switch self {
        case .stars: return #"{"sha":"WuSKcxG9DtK3rU7ZajTWk/mA1gQ+EaJJaGGKNxWIPA0=","root":"AXESIJAIPjmt5AwD7kwAG3sLe0MhcpVKXDIH5yMIr/nl3Brs","assets":[{"path":"/","offset":844,"size":420,"cid":"AVUSILpiUMiHLNdEycUFbGcNNsVe939GVo/8zKGteJ+pHfG/","mime":"text/html; charset=utf-8"},{"path":"/glow.js","offset":1303,"size":54524,"cid":"AVUSIIYK7aKJ0LMmkhAO5n/zmzonxDGQ0rkHX4/BLCLB9Ccb","mime":"text/javascript; charset=utf-8"},{"path":"/icon.png","offset":55865,"size":1715,"cid":"AVUSIF9NHBGFjXc+ltMDKyE2BX0dxeH1hIi8Vz5zGMbcD78f","mime":"image/png"},{"path":"/style.css","offset":57618,"size":363,"cid":"AVUSIKNSeuwhK5wal9xOksO88VqO1tHwynf4Jp+RmfcxD7PK","mime":"text/css; charset=utf-8"}]}"#
        case .garden: return #"{"sha":"cC1aX3vWoxo8LaWC1ygUngVSYzCxKTfVRxigT0DWBys=","root":"AXESIEdZrwHLTSzPSb5OtilVIzy4IOpRkqwtuFUnh9l7jdQ7","assets":[{"path":"/","offset":877,"size":421,"cid":"AVUSIHAjO4fzuTnNmwLgEDSYlfSgchiy+I+BrDIMQm0HsosK","mime":"text/html; charset=utf-8"},{"path":"/glow.js","offset":1337,"size":74477,"cid":"AVUSIJOYOk/MNmVxCcymMFppi6X20di+3vwxrjVF8PNkk0vH","mime":"text/javascript; charset=utf-8"},{"path":"/icon.png","offset":75852,"size":1717,"cid":"AVUSIESJpe0FyyNvwx1izW1yniXpBh0lqJQfewSelwNEnDl8","mime":"image/png"},{"path":"/style.css","offset":77607,"size":363,"cid":"AVUSIKNSeuwhK5wal9xOksO88VqO1tHwynf4Jp+RmfcxD7PK","mime":"text/css; charset=utf-8"}]}"#
        }
    }
}

nonisolated struct GlowBundle: Sendable {
    let stars, garden: TilePackage
    let words: [String]

    private nonisolated struct Response: Decodable {
        let v: Int
        let stars, garden: Data
        let words: [String]
    }

    static let limit = 512 * 1024

    static func validate(_ words: [String]) throws {
        guard words.count <= 256, Set(words).count == words.count, words.allSatisfy({
            (1...48).contains($0.utf16.count) && $0.lowercased() == $0 &&
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == $0 &&
                !$0.unicodeScalars.contains { $0.properties.generalCategory == .control }
        }) else { throw URLError(.cannotParseResponse) }
    }

    private init(stars: TilePackage, garden: TilePackage) {
        self.stars = stars
        self.garden = garden
        self.words = []
    }

    var preview: Self { Self(stars: self.stars, garden: self.garden) }

    init() throws {
        self.stars = try GlowScene.stars.package(GlowScene.stars.bundledBytes())
        self.garden = try GlowScene.garden.package(GlowScene.garden.bundledBytes())
        self.words = []
    }

    init(bytes: Data) throws {
        guard bytes.count <= Self.limit else { throw URLError(.dataLengthExceedsMaximum) }
        let response = try JSONDecoder().decode(Response.self, from: bytes)
        guard response.v == 1 else { throw URLError(.cannotParseResponse) }
        try Self.validate(response.words)
        self.stars = try GlowScene.stars.checkedPackage(response.stars)
        self.garden = try GlowScene.garden.checkedPackage(response.garden)
        self.words = response.words
    }
}

nonisolated struct GlowOwner: Codable, Equatable, Sendable {
    let id: UUID
    let identity: String

    static func capabilities(_ object: [String: Any]) -> [String]? {
        guard let value = object["capabilities"] else { return [] }
        return value as? [String]
    }

    static func stamp() throws -> String {
        do {
            let version = try Data(contentsOf: Self.marker)
            guard let stamp = UUID(uuidString: String(decoding: version, as: UTF8.self)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return stamp.uuidString
        } catch CocoaError.fileReadNoSuchFile { return "" }
    }

    private static var marker: URL {
        URL.applicationSupportDirectory.appendingPathComponent("GlowPairing")
    }

    // A fresh pairing can reuse both fingerprint and durable owner ID. Rotate
    // before the credential commit, even if a kill prevents the cleanup hook.
    static func rotate() throws {
        let url = self.marker
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(UUID().uuidString.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    init?(snapshot: PairingCredentialSnapshot) {
        guard let id = snapshot.deviceOwnerID, let identity = snapshot.pairingIdentity,
              snapshot.pairing != nil, snapshot.failedDurableClear == nil else { return nil }
        self.id = id
        guard let stamp = try? Self.stamp() else { return nil }
        self.identity = identity + "/" + stamp
    }

    init(id: UUID, identity: String) {
        self.id = id
        self.identity = identity
    }
}

actor GlowCache {
    private struct Record: Codable {
        let owner: GlowOwner
        var supported = false
        var attempted: Date?
        var refreshed: Date?
        var bytes: Data?
    }

    private let directory: URL
    private var file: URL { self.directory.appendingPathComponent("bundle") }

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("Glow", isDirectory: true)) {
        self.directory = directory
    }

    func clear() throws {
        if FileManager.default.fileExists(atPath: self.file.path) {
            try FileManager.default.removeItem(at: self.file)
        }
    }

    private func read(_ owner: GlowOwner) throws -> Record {
        if FileManager.default.fileExists(atPath: self.file.path) {
            let bytes = try Data(contentsOf: self.file, options: .mappedIfSafe)
            if bytes.count < GlowBundle.limit * 2,
               let record = try? PropertyListDecoder().decode(Record.self, from: bytes),
               record.owner == owner { return record }
            try self.clear()
        }
        return Record(owner: owner)
    }

    private func write(_ record: Record) throws {
        var directory = self.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)
        try PropertyListEncoder().encode(record).write(to: self.file, options: [.atomic, .completeFileProtection])
    }

    func cached(for owner: GlowOwner) throws -> GlowBundle? {
        let record = try self.read(owner)
        guard record.supported else { return nil }
        // An advertised journal can accept a glow before its first word list arrives.
        guard let bytes = record.bytes else { return try GlowBundle() }
        return try GlowBundle(bytes: bytes)
    }

    static func due(lastSuccess: Date?, attempted: Date?, now: Date) -> Bool {
        if let lastSuccess, now.timeIntervalSince(lastSuccess) < 86400 { return false }
        return attempted.map { now.timeIntervalSince($0) >= 60 } ?? true
    }

    func retryDelay(for owner: GlowOwner, now: Date) throws -> Double? {
        let record = try self.read(owner)
        guard record.supported, record.bytes == nil, let attempted = record.attempted else { return nil }
        return min(60, max(0, 60 - now.timeIntervalSince(attempted)))
    }

    func admit(_ owner: GlowOwner, supported: Bool, now: Date) throws -> Bool {
        var record = try self.read(owner)
        let due = supported && Self.due(lastSuccess: record.refreshed, attempted: record.attempted, now: now)
        if due || record.supported != supported {
            record.supported = supported
            if due { record.attempted = now }
            try self.write(record)
        }
        return due
    }

    func install(_ bytes: Data, for owner: GlowOwner) throws -> GlowBundle {
        let bundle = try GlowBundle(bytes: bytes)
        try Task.checkCancellation()
        var record = try self.read(owner)
        guard record.supported else { throw CancellationError() }
        record.refreshed = Date()
        record.bytes = bytes
        try self.write(record)
        return bundle
    }
}
