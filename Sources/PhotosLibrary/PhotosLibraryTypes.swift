// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// Wire-compatible album membership entry sent during metadata-only scan.
nonisolated struct PhotosAlbumRef: Codable, Equatable, Sendable {
    let id: String
    /// `"user"` or `"smart"`.
    let kind: String
    let subtype: Int
    let title: String?
}

/// Wire-compatible smart-album catalog entry sent at scan start.
nonisolated struct PhotosSmartAlbumEntry: Codable, Equatable, Sendable {
    let id: String
    let subtype: Int
    let title: String?
    let count: Int
}

/// Camera GPS coordinates from PhotoKit metadata (never pixel bytes).
nonisolated struct PhotosAssetLocation: Codable, Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let horizontalAccuracy: Double?
    let altitude: Double?
}

/// Extended optional asset metadata (never pixel bytes).
nonisolated struct PhotosAssetExtended: Codable, Equatable, Sendable {
    let caption: String?
    let keywords: [String]
    let rating: Double?
    let uti: String?
    let originalFilename: String?
}

/// One metadata-only scanned library asset row. Never carries pixel bytes.
/// Hidden assets are excluded before row construction.
nonisolated struct PhotosScanAssetRow: Codable, Equatable, Sendable {
    let id: String
    let cloudId: String?
    let capturedAt: String?
    let modifiedAt: String?
    let mediaType: String
    let width: Int?
    let height: Int?
    let duration: Double?
    let favorite: Bool
    let hidden: Bool
    let edited: Bool
    let screenshot: Bool
    let livePhoto: Bool
    let panorama: Bool
    let hdr: Bool
    let depth: Bool
    let burstIdentifier: String?
    let representsBurst: Bool
    let burstSelection: UInt
    let sourceType: String?
    let location: PhotosAssetLocation?
    let albums: [PhotosAlbumRef]
    let extended: PhotosAssetExtended?

    init(
        id: String,
        cloudId: String?,
        capturedAt: String?,
        modifiedAt: String?,
        mediaType: String,
        width: Int?,
        height: Int?,
        duration: Double?,
        favorite: Bool,
        hidden: Bool,
        edited: Bool,
        screenshot: Bool,
        livePhoto: Bool,
        panorama: Bool,
        hdr: Bool,
        depth: Bool,
        burstIdentifier: String?,
        representsBurst: Bool,
        burstSelection: UInt,
        sourceType: String? = nil,
        location: PhotosAssetLocation?,
        albums: [PhotosAlbumRef],
        extended: PhotosAssetExtended?
    ) {
        self.id = id
        self.cloudId = cloudId
        self.capturedAt = capturedAt
        self.modifiedAt = modifiedAt
        self.mediaType = mediaType
        self.width = width
        self.height = height
        self.duration = duration
        self.favorite = favorite
        self.hidden = hidden
        self.edited = edited
        self.screenshot = screenshot
        self.livePhoto = livePhoto
        self.panorama = panorama
        self.hdr = hdr
        self.depth = depth
        self.burstIdentifier = burstIdentifier
        self.representsBurst = representsBurst
        self.burstSelection = burstSelection
        self.sourceType = sourceType
        self.location = location
        self.albums = albums
        self.extended = extended
    }
}

/// Summary returned after completing a full metadata-only scan.
nonisolated struct PhotosFullScanSummary: Equatable, Sendable {
    let totalItems: Int
    let earliestItemAt: String?
    let changeToken: Data?
}

/// Result of querying incremental `PHPersistentChangeToken` metadata deltas.
nonisolated enum PhotosMetadataChanges: Equatable, Sendable {
    case delta(addedOrUpdated: [PhotosScanAssetRow], removedIDs: [String], token: Data?)
    case expired(reason: String)
    case tooLarge(changedCount: Int)
    case cancelled
    case failed(domain: String, code: Int, summary: String)

    static let expired: Self = .expired(reason: ScreenshotsChangeExpiryReason.tokenExpired.rawValue)
}

/// Result of exporting a reduced 512 px JPEG copy for one wanted asset.
nonisolated enum PhotosCopyExportResult: Equatable, Sendable {
    case jpeg(Data)
    case missingOnDevice
    case icloudWaiting
    case failed
}

/// Journal acknowledgement of a copy or a non-copy status report.
nonisolated enum PhotosCopyReceipt: Equatable, Sendable {
    case received
    case landed
    case alreadyReceived
    case leftOut(reason: String)
    case acknowledgedGone
    case deferred
    case gone
    case icloudWaiting

    private struct Reply: Decodable, Sendable {
        let status: String?
        let reason: String?
        let ok: Bool?
        let day: String?
        let stream: String?
        let segment: String?
        let receiptID: String?
        let duplicate: Bool?

        enum CodingKeys: String, CodingKey {
            case status, reason, ok, day, stream, segment, duplicate
            case receiptID = "receipt_id"
        }
    }

    static func decode(_ data: Data, submittedStatus: String) throws -> Self {
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        switch (submittedStatus, reply.status) {
        case ("ok", "received"):
            guard reply.day?.isEmpty == false, reply.stream == "photos",
                  reply.segment?.isEmpty == false, reply.receiptID?.isEmpty == false
            else { throw PhotosLibraryTransportError.decodeFailed }
            return reply.duplicate == true ? .alreadyReceived : .received
        case ("ok", "landed"): return .landed
        case ("ok", "already_received"): return .alreadyReceived
        case ("ok", "left_out"):
            guard let reason = reply.reason else { throw PhotosLibraryTransportError.decodeFailed }
            return .leftOut(reason: reason)
        case ("gone", "gone") where reply.ok == true: return .gone
        case ("gone", nil) where reply.ok == true: return .acknowledgedGone
        case ("icloud_waiting", nil), ("icloud_waiting", "icloud_waiting"):
            guard reply.ok == true else { throw PhotosLibraryTransportError.decodeFailed }
            return .icloudWaiting
        case ("gone", "deferred"), ("icloud_waiting", "deferred"):
            guard reply.ok == true else { throw PhotosLibraryTransportError.decodeFailed }
            return .deferred
        default: throw PhotosLibraryTransportError.decodeFailed
        }
    }
}

/// One wanted photo item leased from `/app/devices/photos-library/wanted`.
nonisolated struct PhotosWantedItem: Codable, Equatable, Sendable {
    let assetID: String
    let cloudID: String?
    let maxEdge: Int
    let capturedAt: String?
    let reasonKind: String
    var canReportGone: Bool?

    enum CodingKeys: String, CodingKey {
        case assetID = "asset_id"
        case cloudID = "cloud_id"
        case maxEdge = "max_edge"
        case capturedAt = "captured_at"
        case reasonKind = "reason_kind"
        case canReportGone = "can_report_gone"
    }
}

/// Response from `GET /app/devices/photos-library/wanted`.
nonisolated struct PhotosWantedResponse: Codable, Equatable, Sendable {
    let paused: Bool
    let range: String?
    let wanted: [PhotosWantedItem]
    let remaining: Int
    var backpressured: Bool?
}

/// Request body for `POST /app/devices/photos-library/scan/start`.
nonisolated struct PhotosScanStartPayload: Encodable, Sendable {
    let scanID: UUID?
    let activate: Bool
    let deviceName: String
    let deviceKind: String
    let accessState: String
    let totalItems: Int
    let smartAlbums: [PhotosSmartAlbumEntry]
    let clientOSMajor: Int?
    let clientPlatform: String?

    init(
        scanID: UUID?,
        activate: Bool,
        deviceName: String,
        deviceKind: String,
        accessState: String,
        totalItems: Int,
        smartAlbums: [PhotosSmartAlbumEntry],
        clientOSMajor: Int? = nil,
        clientPlatform: String? = nil
    ) {
        self.scanID = scanID
        self.activate = activate
        self.deviceName = deviceName
        self.deviceKind = deviceKind
        self.accessState = accessState
        self.totalItems = totalItems
        self.smartAlbums = smartAlbums
        self.clientOSMajor = clientOSMajor
        self.clientPlatform = clientPlatform
    }

    enum CodingKeys: String, CodingKey {
        case scanID = "scan_id"
        case deviceName = "device_name"
        case deviceKind = "device_kind"
        case accessState = "access_state"
        case totalItems = "total_items"
        case activate
        case smartAlbums = "smart_albums"
        case clientOSMajor = "client_os_major"
        case clientPlatform = "client_platform"
    }
}

/// Request body for `POST /app/devices/photos-library/scan/batch`.
nonisolated struct PhotosScanBatchPayload: Encodable, Sendable {
    let scanID: UUID?
    let batchIndex: Int
    let rows: [PhotosScanAssetRow]
    let itemsChecked: Int

    enum CodingKeys: String, CodingKey {
        case scanID = "scan_id"
        case batchIndex = "batch_index"
        case rows
        case itemsChecked = "items_checked"
    }
}

/// Request body for `POST /app/devices/photos-library/scan/finish`.
nonisolated struct PhotosScanFinishPayload: Encodable, Sendable {
    let scanID: UUID?
    let itemsChecked: Int
    let earliestItemAt: String?
    let accessState: String
    let icloudWaitingCount: Int

    enum CodingKeys: String, CodingKey {
        case scanID = "scan_id"
        case itemsChecked = "items_checked"
        case earliestItemAt = "earliest_item_at"
        case accessState = "access_state"
        case icloudWaitingCount = "icloud_waiting_count"
    }
}

/// Request body for `POST /app/devices/photos-library/scan/changes`.
nonisolated struct PhotosScanChangesPayload: Encodable, Sendable {
    let addedOrUpdated: [PhotosScanAssetRow]
    let removedIDs: [String]
    let smartAlbums: [PhotosSmartAlbumEntry]?
    let accessState: String
    let icloudWaitingCount: Int
    let clientOSMajor: Int?
    let clientPlatform: String?

    init(
        addedOrUpdated: [PhotosScanAssetRow],
        removedIDs: [String],
        smartAlbums: [PhotosSmartAlbumEntry]?,
        accessState: String,
        icloudWaitingCount: Int,
        clientOSMajor: Int? = nil,
        clientPlatform: String? = nil
    ) {
        self.addedOrUpdated = addedOrUpdated
        self.removedIDs = removedIDs
        self.smartAlbums = smartAlbums
        self.accessState = accessState
        self.icloudWaitingCount = icloudWaitingCount
        self.clientOSMajor = clientOSMajor
        self.clientPlatform = clientPlatform
    }

    enum CodingKeys: String, CodingKey {
        case addedOrUpdated = "added_or_updated"
        case removedIDs = "removed_ids"
        case smartAlbums = "smart_albums"
        case accessState = "access_state"
        case icloudWaitingCount = "icloud_waiting_count"
        case clientOSMajor = "client_os_major"
        case clientPlatform = "client_platform"
    }
}

/// Request body for `POST /app/devices/photos-library/status`.
nonisolated struct PhotosDeviceStatusPayload: Encodable, Sendable {
    let deviceName: String
    let deviceKind: String
    let accessState: String
    let icloudWaitingCount: Int
    let scanPaused: Bool
    let sourceEnabled: Bool?

    init(
        deviceName: String,
        deviceKind: String,
        accessState: String,
        icloudWaitingCount: Int,
        scanPaused: Bool,
        sourceEnabled: Bool? = nil
    ) {
        self.deviceName = deviceName
        self.deviceKind = deviceKind
        self.accessState = accessState
        self.icloudWaitingCount = icloudWaitingCount
        self.scanPaused = scanPaused
        self.sourceEnabled = sourceEnabled
    }

    enum CodingKeys: String, CodingKey {
        case deviceName = "device_name"
        case deviceKind = "device_kind"
        case accessState = "access_state"
        case icloudWaitingCount = "icloud_waiting_count"
        case scanPaused = "scan_paused"
        case sourceEnabled = "source_enabled"
    }
}

/// Request body for `POST /app/devices/photos-library/copy`.
nonisolated struct PhotosCopyUploadPayload: Encodable, Sendable {
    let assetID: String
    let cloudID: String?
    /// `"ok"`, `"gone"`, or `"icloud_waiting"`.
    let status: String
    let jpegBase64: String?
    let receiptMode: String?

    enum CodingKeys: String, CodingKey {
        case assetID = "asset_id"
        case cloudID = "cloud_id"
        case status
        case jpegBase64 = "jpeg_base64"
        case receiptMode = "receipt_mode"
    }
}

/// Capability and source wire constants for the Photos Library source.
nonisolated enum PhotosLibraryWire {
    static let sourceKey = "photos"
    static let capability = "photos_library"
    static let scanBatchSize = 250
    static let maxDeltaRowsForChanges = 2_000
    static let maxDeltaDeletedForChanges = 8_000
    static let maxDeltaBytesForChanges = 4 * 1024 * 1024
    static let wantedBatchLimit = 20
    static let copyMaxEdge = 512
    static let copyJpegQuality: CGFloat = 0.85

    static func accessString(_ access: ScreenshotsAccess) -> String {
        switch access {
        case .full: "authorized"
        case .limited: "limited"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not_determined"
        }
    }
}
