// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated struct GarminDeviceDescriptor: Codable, Equatable, Sendable {
    let uuid: String
    let friendlyName: String?
    let modelName: String?
    let partNumber: String?
    /// Optional `NSSecureCoding` archive of the SDK device object for Bluetooth state restoration.
    let archivedDeviceData: Data?

    init(
        uuid: String,
        friendlyName: String? = nil,
        modelName: String? = nil,
        partNumber: String? = nil,
        archivedDeviceData: Data? = nil
    ) {
        self.uuid = uuid
        self.friendlyName = friendlyName
        self.modelName = modelName
        self.partNumber = partNumber
        self.archivedDeviceData = archivedDeviceData
    }
}

nonisolated struct GarminWatchContactRecord: Codable, Equatable, Sendable {
    var isActivated: Bool
    var device: GarminDeviceDescriptor?
    var lastContactAt: Date?
    var firstReceiptAt: Date?
    var watchProtoVersion: Int?
    var waitingSlabs: Int?
    var storageFull: Bool
    var lastEndReason: Int
    var lastAckTzKey: String?

    static let inactive = GarminWatchContactRecord(
        isActivated: false,
        device: nil,
        lastContactAt: nil,
        firstReceiptAt: nil,
        watchProtoVersion: nil,
        waitingSlabs: nil,
        storageFull: false,
        lastEndReason: GarminSlv3Protocol.endNone,
        lastAckTzKey: nil
    )
}

/// Durable local store for Garmin watch activation, linked device identity, and last check-in state.
/// Reads only local disk and never imports or calls the Garmin SDK.
nonisolated final class GarminWatchContactStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    static func defaultFileURL() -> URL {
        if let appGroup = try? AppGroupContainer.rootURL() {
            return appGroup.appendingPathComponent("garmin_watch_state.json", isDirectory: false)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("garmin_watch_state.json", isDirectory: false)
    }

    func load() -> GarminWatchContactRecord {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.loadUnlocked()
    }

    @discardableResult
    func update(_ transform: (inout GarminWatchContactRecord) -> Void) -> GarminWatchContactRecord {
        self.lock.lock()
        defer { self.lock.unlock() }
        var record = self.loadUnlocked()
        transform(&record)
        self.saveUnlocked(record)
        return record
    }

    private func loadUnlocked() -> GarminWatchContactRecord {
        guard let data = try? Data(contentsOf: self.fileURL),
              let decoded = try? JSONDecoder().decode(GarminWatchContactRecord.self, from: data)
        else {
            return .inactive
        }
        return decoded
    }

    private func saveUnlocked(_ record: GarminWatchContactRecord) {
        let dir = self.fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: self.fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
