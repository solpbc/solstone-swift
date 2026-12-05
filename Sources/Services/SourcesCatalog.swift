// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

nonisolated struct SourcesCatalogPayload: Codable, Equatable, Sendable {
    struct Waiting: Codable, Equatable, Sendable {
        let repairsCount: Int
        let stagedReviews: [StagedReview]
        let activeUploadsCount: Int

        enum CodingKeys: String, CodingKey {
            case repairsCount = "repairs_count"
            case stagedReviews = "staged_reviews"
            case activeUploadsCount = "active_uploads_count"
        }

        init(
            repairsCount: Int = 0,
            stagedReviews: [StagedReview] = [],
            activeUploadsCount: Int = 0
        ) {
            self.repairsCount = repairsCount
            self.stagedReviews = stagedReviews
            self.activeUploadsCount = activeUploadsCount
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.repairsCount = try container.decodeIfPresent(Int.self, forKey: .repairsCount) ?? 0
            self.stagedReviews = try container.decodeIfPresent([StagedReview].self, forKey: .stagedReviews) ?? []
            self.activeUploadsCount = try container.decodeIfPresent(Int.self, forKey: .activeUploadsCount) ?? 0
        }
    }

    struct StagedReview: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let source: String
        let displayName: String
        let fileName: String
        let days: Int?
        let thoughts: Int?
        let href: String

        enum CodingKeys: String, CodingKey {
            case id
            case source
            case displayName = "display_name"
            case fileName = "file_name"
            case days
            case thoughts
            case href
        }

        init(
            id: String,
            source: String,
            displayName: String,
            fileName: String,
            days: Int? = nil,
            thoughts: Int? = nil,
            href: String
        ) {
            self.id = id
            self.source = source
            self.displayName = displayName
            self.fileName = fileName
            self.days = days
            self.thoughts = thoughts
            self.href = href
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decode(String.self, forKey: .id)
            self.source = try container.decodeIfPresent(String.self, forKey: .source) ?? ""
            self.displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
            self.fileName = try container.decodeIfPresent(String.self, forKey: .fileName) ?? ""
            self.days = try container.decodeIfPresent(Int.self, forKey: .days)
            self.thoughts = try container.decodeIfPresent(Int.self, forKey: .thoughts)
            self.href = try container.decodeIfPresent(String.self, forKey: .href) ?? ""
        }

        /// Validated `/app/import/<id>` destination derived strictly from the validated import ID.
        var validatedDetailPath: String? {
            ShareImportID.detailPath(for: self.id)
        }

        var preferredTitle: String {
            let trimmedDisplay = self.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDisplay.isEmpty { return trimmedDisplay }
            let trimmedFile = self.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFile.isEmpty { return trimmedFile }
            return self.id
        }
    }

    struct SyncItem: Codable, Equatable, Identifiable, Sendable {
        let slug: String
        let name: String
        let description: String
        let icon: String
        let status: String
        let statusLabel: String
        let href: String
        let synonyms: [String]

        var id: String { self.slug }

        enum CodingKeys: String, CodingKey {
            case slug
            case name
            case description
            case icon
            case status
            case statusLabel = "status_label"
            case href
            case synonyms
        }

        init(
            slug: String,
            name: String,
            description: String,
            icon: String,
            status: String,
            statusLabel: String,
            href: String,
            synonyms: [String] = []
        ) {
            self.slug = slug
            self.name = name
            self.description = description
            self.icon = icon
            self.status = status
            self.statusLabel = statusLabel
            self.href = href
            self.synonyms = synonyms
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.slug = try container.decode(String.self, forKey: .slug)
            self.name = try container.decode(String.self, forKey: .name)
            self.description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
            self.icon = try container.decodeIfPresent(String.self, forKey: .icon) ?? ""
            self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "available"
            self.statusLabel = try container.decodeIfPresent(String.self, forKey: .statusLabel) ?? ""
            self.href = try container.decodeIfPresent(String.self, forKey: .href) ?? ""
            self.synonyms = try container.decodeIfPresent([String].self, forKey: .synonyms) ?? []
        }

        var validatedPath: String? {
            SourcesCatalogHelpers.validatedJournalPath(self.href, allowedPrefix: "/app/sources/")
        }
    }

    struct CategoryItem: Codable, Equatable, Identifiable, Sendable {
        let slug: String
        let label: String

        var id: String { self.slug }
    }

    struct ImporterItem: Codable, Equatable, Identifiable, Sendable {
        let slug: String
        let name: String
        let description: String
        let icon: String
        let scopeLabel: String
        let categories: [String]
        let synonyms: [String]
        let family: [String]
        let popular: Bool
        let heavyDesktop: Bool
        let hasGuide: Bool
        let accept: String
        let href: String

        var id: String { self.slug }

        enum CodingKeys: String, CodingKey {
            case slug
            case name
            case description
            case icon
            case scopeLabel = "scope_label"
            case categories
            case synonyms
            case family
            case popular
            case heavyDesktop = "heavy_desktop"
            case hasGuide = "has_guide"
            case accept
            case href
        }

        init(
            slug: String,
            name: String,
            description: String,
            icon: String,
            scopeLabel: String,
            categories: [String] = [],
            synonyms: [String] = [],
            family: [String] = [],
            popular: Bool = false,
            heavyDesktop: Bool = false,
            hasGuide: Bool = true,
            accept: String = "",
            href: String
        ) {
            self.slug = slug
            self.name = name
            self.description = description
            self.icon = icon
            self.scopeLabel = scopeLabel
            self.categories = categories
            self.synonyms = synonyms
            self.family = family
            self.popular = popular
            self.heavyDesktop = heavyDesktop
            self.hasGuide = hasGuide
            self.accept = accept
            self.href = href
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.slug = try container.decode(String.self, forKey: .slug)
            self.name = try container.decode(String.self, forKey: .name)
            self.description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
            self.icon = try container.decodeIfPresent(String.self, forKey: .icon) ?? ""
            self.scopeLabel = try container.decodeIfPresent(String.self, forKey: .scopeLabel) ?? ""
            self.categories = try container.decodeIfPresent([String].self, forKey: .categories) ?? []
            self.synonyms = try container.decodeIfPresent([String].self, forKey: .synonyms) ?? []
            self.family = try container.decodeIfPresent([String].self, forKey: .family) ?? []
            self.popular = try container.decodeIfPresent(Bool.self, forKey: .popular) ?? false
            self.heavyDesktop = try container.decodeIfPresent(Bool.self, forKey: .heavyDesktop) ?? false
            self.hasGuide = try container.decodeIfPresent(Bool.self, forKey: .hasGuide) ?? false
            self.accept = try container.decodeIfPresent(String.self, forKey: .accept) ?? ""
            self.href = try container.decodeIfPresent(String.self, forKey: .href) ?? ""
        }

        var validatedPath: String? {
            SourcesCatalogHelpers.validatedJournalPath(self.href, allowedPrefix: "/app/import/")
        }
    }

    struct DeviceItem: Codable, Equatable, Identifiable, Sendable {
        let clientID: String
        let label: String
        let platform: String
        let kind: String
        let lastSeenAt: String?
        let activeSources: [String]

        var id: String { self.clientID }

        enum CodingKeys: String, CodingKey {
            case clientID = "client_id"
            case label
            case platform
            case kind
            case lastSeenAt = "last_seen_at"
            case activeSources = "active_sources"
        }

        init(
            clientID: String,
            label: String,
            platform: String,
            kind: String,
            lastSeenAt: String? = nil,
            activeSources: [String] = []
        ) {
            self.clientID = clientID
            self.label = label
            self.platform = platform
            self.kind = kind
            self.lastSeenAt = lastSeenAt
            self.activeSources = activeSources
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.clientID = try container.decode(String.self, forKey: .clientID)
            self.label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
            self.platform = try container.decodeIfPresent(String.self, forKey: .platform) ?? ""
            self.kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? ""
            self.lastSeenAt = try container.decodeIfPresent(String.self, forKey: .lastSeenAt)
            self.activeSources = try container.decodeIfPresent([String].self, forKey: .activeSources) ?? []
        }
    }

    struct DeviceSourceItem: Codable, Equatable, Identifiable, Sendable {
        let slug: String
        let name: String
        let description: String
        let icon: String
        let platforms: [String]
        let scopeLabel: String
        let synonyms: [String]
        let activeOn: [String]

        var id: String { self.slug }

        enum CodingKeys: String, CodingKey {
            case slug
            case name
            case description
            case icon
            case platforms
            case scopeLabel = "scope_label"
            case synonyms
            case activeOn = "active_on"
        }

        init(
            slug: String,
            name: String,
            description: String,
            icon: String,
            platforms: [String] = [],
            scopeLabel: String,
            synonyms: [String] = [],
            activeOn: [String] = []
        ) {
            self.slug = slug
            self.name = name
            self.description = description
            self.icon = icon
            self.platforms = platforms
            self.scopeLabel = scopeLabel
            self.synonyms = synonyms
            self.activeOn = activeOn
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.slug = try container.decode(String.self, forKey: .slug)
            self.name = try container.decode(String.self, forKey: .name)
            self.description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
            self.icon = try container.decodeIfPresent(String.self, forKey: .icon) ?? ""
            self.platforms = try container.decodeIfPresent([String].self, forKey: .platforms) ?? []
            self.scopeLabel = try container.decodeIfPresent(String.self, forKey: .scopeLabel) ?? ""
            self.synonyms = try container.decodeIfPresent([String].self, forKey: .synonyms) ?? []
            self.activeOn = try container.decodeIfPresent([String].self, forKey: .activeOn) ?? []
        }
    }

    let version: Int
    let waiting: Waiting
    let syncs: [SyncItem]
    let categories: [CategoryItem]
    let importers: [ImporterItem]
    let devices: [DeviceItem]
    let devicesUnavailable: Bool
    let deviceSources: [DeviceSourceItem]

    enum CodingKeys: String, CodingKey {
        case version
        case waiting
        case syncs
        case categories
        case importers
        case devices
        case devicesUnavailable = "devices_unavailable"
        case deviceSources = "device_sources"
    }

    init(
        version: Int = 1,
        waiting: Waiting = Waiting(),
        syncs: [SyncItem] = [],
        categories: [CategoryItem] = [],
        importers: [ImporterItem] = [],
        devices: [DeviceItem] = [],
        devicesUnavailable: Bool = false,
        deviceSources: [DeviceSourceItem] = []
    ) {
        self.version = version
        self.waiting = waiting
        self.syncs = syncs
        self.categories = categories
        self.importers = importers
        self.devices = devices
        self.devicesUnavailable = devicesUnavailable
        self.deviceSources = deviceSources
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decode(Int.self, forKey: .version)
        guard decodedVersion == 1 else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unsupported sources catalog version \(decodedVersion)"
                )
            )
        }
        self.version = decodedVersion
        self.waiting = try container.decodeIfPresent(Waiting.self, forKey: .waiting) ?? Waiting()
        self.syncs = try container.decodeIfPresent([SyncItem].self, forKey: .syncs) ?? []
        self.categories = try container.decodeIfPresent([CategoryItem].self, forKey: .categories) ?? []
        self.importers = try container.decodeIfPresent([ImporterItem].self, forKey: .importers) ?? []
        self.devices = try container.decodeIfPresent([DeviceItem].self, forKey: .devices) ?? []
        self.devicesUnavailable = try container.decodeIfPresent(Bool.self, forKey: .devicesUnavailable) ?? false
        self.deviceSources = try container.decodeIfPresent([DeviceSourceItem].self, forKey: .deviceSources) ?? []
    }
}

nonisolated enum SourcesCatalogFetchResult: Equatable, Sendable {
    case loaded(SourcesCatalogPayload)
    case unsupported
    case unauthorized
    case unavailable
}

nonisolated enum SourcesCatalogLoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded(SourcesCatalogPayload)
    case unsupported
    case unavailable

    var payload: SourcesCatalogPayload? {
        if case .loaded(let catalog) = self {
            return catalog
        }
        return nil
    }
}

nonisolated struct OtherDeviceSourceRow: Identifiable, Equatable, Sendable {
    let source: SourcesCatalogPayload.DeviceSourceItem
    let otherDeviceLabels: [String]

    var id: String { self.source.slug }
}

nonisolated enum SourcesCatalogHelpers {
    static let currentPlatformPhone = "ios"
    static let currentPlatformPad = "ipados"

    static func platformSlug(isPad: Bool) -> String {
        isPad ? Self.currentPlatformPad : Self.currentPlatformPhone
    }

    /// Normalizes a client certificate fingerprint or server `client_id` so comparisons match
    /// whether or not the `"sha256:"` prefix or uppercase hex appears on either side.
    static func normalizedClientID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("sha256:") {
            let stripped = String(trimmed.dropFirst("sha256:".count))
            return stripped.isEmpty ? nil : stripped
        }
        return trimmed
    }

    static func selfClientIDSet(sharedSelfCID: String?, localFingerprintHex: String?) -> Set<String> {
        Set([
            Self.normalizedClientID(sharedSelfCID),
            Self.normalizedClientID(localFingerprintHex),
        ].compactMap { $0 })
    }

    /// Derives read-only Section 4 ("available on your other devices") rows from the live catalog.
    /// Strictly excludes this device's own `client_id` from `active_on` and device lookups.
    /// Fails closed when `selfClientIDs` is empty: suppresses `"used on ..."` attribution and
    /// includes only sources unavailable on `currentPlatform` so this device can never appear as another.
    static func otherDeviceRows(
        catalog: SourcesCatalogPayload,
        currentPlatform: String,
        selfClientIDs: Set<String>
    ) -> [OtherDeviceSourceRow] {
        let normalizedPlatform = currentPlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let failClosed = selfClientIDs.isEmpty

        var otherDeviceLabelByNormalizedID: [String: String] = [:]
        if !failClosed {
            for device in catalog.devices {
                guard let normalizedID = Self.normalizedClientID(device.clientID),
                      !selfClientIDs.contains(normalizedID)
                else { continue }
                let label = device.label.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackKind = device.kind.trimmingCharacters(in: .whitespacesAndNewlines)
                let chosen = !label.isEmpty ? label : fallbackKind
                if !chosen.isEmpty {
                    otherDeviceLabelByNormalizedID[normalizedID] = chosen
                }
            }
        }

        var rows: [OtherDeviceSourceRow] = []
        for source in catalog.deviceSources {
            let availableHere = source.platforms.contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedPlatform
            }
            var labels: [String] = []
            if !failClosed {
                var seenLabels = Set<String>()
                for rawCID in source.activeOn {
                    guard let normalizedCID = Self.normalizedClientID(rawCID),
                          !selfClientIDs.contains(normalizedCID),
                          let label = otherDeviceLabelByNormalizedID[normalizedCID],
                          seenLabels.insert(label).inserted
                    else { continue }
                    labels.append(label)
                }
            }
            if !availableHere || !labels.isEmpty {
                rows.append(OtherDeviceSourceRow(source: source, otherDeviceLabels: labels))
            }
        }
        return rows
    }

    /// Validates an in-app journal relative path (preserving `#` fragments and `?` query)
    /// while refusing scheme, authority, credentials, `//`, control characters, or paths
    /// outside `allowedPrefix`.
    static func validatedJournalPath(_ raw: String?, allowedPrefix: String) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.utf8.contains(0x0D),
              !trimmed.utf8.contains(0x0A),
              !trimmed.contains("@"),
              !trimmed.hasPrefix("//"),
              let components = URLComponents(string: trimmed),
              components.scheme == nil,
              components.host == nil,
              components.user == nil,
              components.password == nil,
              components.percentEncodedPath.hasPrefix(allowedPrefix),
              !components.percentEncodedPath.hasPrefix("//"),
              !components.percentEncodedPath.contains("..")
        else {
            return nil
        }
        return trimmed
    }

    static func searchTerms(for query: String) -> [String] {
        query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    static func matches(terms: [String], fields: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        let haystack = fields.joined(separator: " ").lowercased()
        return terms.allSatisfy { haystack.contains($0) }
    }

    /// Local fallback synonyms for Section 1 so searching works even when offline or unpaired.
    static func localFallbackSynonyms(for route: SourceRoute) -> [String] {
        switch route {
        case .audio: ["microphone", "voice", "sound", "recordings", "ambient"]
        case .screencast: ["screen", "display", "apps", "windows", "activity"]
        case .location: ["places", "gps", "visits", "map", "travel"]
        case .calendar: ["events", "schedule", "meetings", "apple calendar", "google calendar", "ics"]
        case .safari: ["browser", "web", "pages", "reading", "ios"]
        case .watch: ["apple watch", "garmin", "wrist", "voice", "recordings"]
        case .obsidian: ["vault", "markdown", "notes", "md", "wiki"]
        case .screenshots: ["screen grabs", "images", "pictures"]
        case .photos: ["apple photos", "camera roll", "pictures", "library"]
        case .folders: ["files", "directory", "local folders", "documents"]
        }
    }

    static func catalogDeviceSourceSlug(for route: SourceRoute) -> String {
        switch route {
        case .screencast: "screen"
        default: route.id
        }
    }

    static func matchesLocalRow(
        _ row: SourcesViewRow,
        terms: [String],
        catalogDeviceSources: [SourcesCatalogPayload.DeviceSourceItem]
    ) -> Bool {
        guard !terms.isEmpty else { return true }
        let slug = Self.catalogDeviceSourceSlug(for: row.route)
        let catalogMatch = catalogDeviceSources.first { $0.slug == slug }
        var fields: [String] = [
            row.source.displayName,
            row.source.id,
            slug,
            row.source.state.label,
        ]
        if let subtext = row.source.subtext {
            fields.append(subtext)
        }
        fields.append(contentsOf: Self.localFallbackSynonyms(for: row.route))
        if let catalogMatch {
            fields.append(catalogMatch.name)
            fields.append(catalogMatch.description)
            fields.append(contentsOf: catalogMatch.synonyms)
        }
        return Self.matches(terms: terms, fields: fields)
    }

    static func matchesSync(_ sync: SourcesCatalogPayload.SyncItem, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        var fields = [sync.slug, sync.name, sync.description, sync.statusLabel]
        fields.append(contentsOf: sync.synonyms)
        return Self.matches(terms: terms, fields: fields)
    }

    static func matchesImporter(_ importer: SourcesCatalogPayload.ImporterItem, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        var fields = [
            importer.slug,
            importer.name,
            importer.description,
            importer.scopeLabel,
        ]
        fields.append(contentsOf: importer.synonyms)
        fields.append(contentsOf: importer.family)
        fields.append(contentsOf: importer.categories)
        return Self.matches(terms: terms, fields: fields)
    }

    static func matchesOtherDevice(_ row: OtherDeviceSourceRow, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        var fields = [
            row.source.slug,
            row.source.name,
            row.source.description,
            row.source.scopeLabel,
        ]
        fields.append(contentsOf: row.source.synonyms)
        fields.append(contentsOf: row.otherDeviceLabels)
        return Self.matches(terms: terms, fields: fields)
    }

    static func matchesChooseFilesRow(terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        return Self.matches(terms: terms, fields: [
            AppStrings.ios_addmore_import_choosefiles(),
            AppStrings.ios_addmore_import_choosefiles_detail(),
            "file", "files", "zip", "pdf", "photo", "photos", "audio", "export", "import", "document",
        ])
    }

    static func sfSymbol(for catalogIcon: String) -> String {
        switch catalogIcon.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mail": "envelope"
        case "mic": "waveform"
        case "monitor": "display"
        case "map-pin": "mappin.and.ellipse"
        case "calendar": "calendar"
        case "camera": "camera"
        case "globe": "globe"
        case "watch": "applewatch"
        case "terminal": "terminal"
        case "book-open", "book": "book.closed"
        case "image": "photo.on.rectangle.angled"
        case "folder": "folder"
        case "file-text": "doc.text"
        case "file": "doc"
        case "message-square", "message-circle": "bubble.left.and.bubble.right"
        case "sparkles": "sparkles"
        case "archive": "archivebox"
        case "activity": "figure.walk"
        case "heart-pulse": "heart.text.square"
        case "rss": "dot.radiowaves.up.forward"
        case "zap": "bolt"
        default: "square.and.arrow.down"
        }
    }
}

@MainActor
@Observable
final class SourcesCatalogStore {
    let client: AuthenticatedHomeClient
    private let credentials: PairingCredentialStore
    private let log = Logger(subsystem: "app.solstone.swift", category: "sources-catalog")
    private let localeProvider: @Sendable () -> String
    private let clock: @Sendable () -> Date

    private(set) var state: SourcesCatalogLoadState = .idle
    private var identity: SharedSources.Identity?
    private var revoked: SharedSources.Identity?
    private var connection: SharedSources.Connection?
    private var loadedIdentity: SharedSources.Identity?
    private var loadedLocale: String?
    private var lastFetchedAt: Date?
    private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var admitted: () -> Bool = { false }
    @ObservationIgnored private var debugLocked = false

    init(
        credentials: PairingCredentialStore,
        client: AuthenticatedHomeClient? = nil,
        localeProvider: @escaping @Sendable () -> String = { AppStrings.language },
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.credentials = credentials
        self.client = client ?? AuthenticatedHomeClient(pairingGeneration: { credentials.snapshot().pairingGeneration })
        self.localeProvider = localeProvider
        self.clock = clock

        credentials.registerOnCredentialInvalidation { [weak self] in self?.forget() }
        credentials.registerOnCredentialReplacement { [weak self] in self?.forget() }
        credentials.registerOnNewPairing { [weak self] in self?.forget() }
    }

    var currentIdentity: SharedSources.Identity? {
        let snapshot = self.credentials.snapshot()
        guard let credential = snapshot.pairingIdentity, let owner = snapshot.deviceOwnerID else { return nil }
        return SharedSources.Identity(credential: credential, owner: owner)
    }

    var catalog: SourcesCatalogPayload? {
        guard !self.debugLocked else { return self.state.payload }
        guard let identity = self.currentIdentity,
              identity != self.revoked,
              self.admitted(),
              self.loadedIdentity == identity,
              self.loadedLocale == self.localeProvider()
        else {
            return nil
        }
        return self.state.payload
    }

    var effectiveLoadState: SourcesCatalogLoadState {
        if self.debugLocked { return self.state }
        guard let identity = self.currentIdentity,
              identity != self.revoked,
              self.admitted()
        else {
            return .idle
        }
        if case .loaded = self.state,
           self.loadedIdentity != identity || self.loadedLocale != self.localeProvider()
        {
            return .idle
        }
        return self.state
    }

    func update(identity: SharedSources.Identity?, connection next: SharedSources.Connection?) {
        guard !self.debugLocked else { return }
        if self.loadedIdentity != nil && self.loadedIdentity != identity {
            self.clearLoadedState()
        }
        if self.identity != identity {
            self.revoked = nil
        }
        let connectionChanged = self.identity != identity || self.connection != next
        if connectionChanged {
            self.stopTask()
            self.identity = identity
            self.connection = next
        }
        if next != nil {
            self.refresh(force: connectionChanged)
        } else if self.loadedIdentity == nil {
            self.state = identity == nil ? .idle : .unavailable
        }
    }

    func refresh(force: Bool = false) {
        guard !self.debugLocked else { return }
        guard let link = self.connection,
              let currentID = self.currentIdentity,
              link.identity == currentID,
              currentID != self.revoked,
              self.admitted()
        else {
            if self.loadedIdentity == nil {
                self.state = .idle
            }
            return
        }

        let locale = self.localeProvider()
        if !force,
           let lastFetchedAt = self.lastFetchedAt,
           self.loadedIdentity == link.identity,
           self.loadedLocale == locale,
           self.clock().timeIntervalSince(lastFetchedAt) < 60
        {
            return
        }

        if self.task != nil {
            if !force { return }
            self.stopTask()
        }

        if self.loadedIdentity != link.identity || self.loadedLocale != locale {
            self.state = .loading
        }

        self.generation &+= 1
        let gen = self.generation
        self.task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == gen {
                    self.task = nil
                }
            }
            let result = await self.client.fetchSourcesCatalog(
                localPort: link.port,
                localeLanguage: locale
            )
            guard !Task.isCancelled,
                  self.generation == gen,
                  self.connection == link,
                  self.currentIdentity == link.identity,
                  self.revoked != link.identity,
                  self.admitted()
            else { return }

            switch result {
            case .loaded(let payload):
                self.loadedIdentity = link.identity
                self.loadedLocale = locale
                self.lastFetchedAt = self.clock()
                self.state = .loaded(payload)
            case .unsupported:
                self.clearLoadedState()
                self.state = .unsupported
            case .unauthorized:
                self.revoke()
            case .unavailable:
                if self.loadedIdentity == link.identity && self.loadedLocale == locale,
                   case .loaded = self.state
                {
                    self.log.debug("Sources catalog refresh unavailable; retaining last snapshot")
                } else {
                    self.state = .unavailable
                }
            }
        }
    }

    func revoke() {
        self.stopTask()
        if let identity = self.currentIdentity {
            self.revoked = identity
        }
        self.clearLoadedState()
        self.state = .unavailable
    }

    func forget() {
        guard !self.debugLocked else { return }
        self.stopTask()
        self.identity = nil
        self.connection = nil
        self.revoked = nil
        self.clearLoadedState()
        self.state = .idle
    }

    private func stopTask() {
        self.generation &+= 1
        self.task?.cancel()
        self.task = nil
    }

    private func clearLoadedState() {
        self.loadedIdentity = nil
        self.loadedLocale = nil
        self.lastFetchedAt = nil
    }

    func waitForInFlightForTesting() async {
        await self.task?.value
    }

#if DEBUG
    func seedForUITest(_ seededState: SourcesCatalogLoadState) {
        self.stopTask()
        self.debugLocked = true
        self.state = seededState
        if case .loaded = seededState {
            self.loadedIdentity = self.currentIdentity
            self.loadedLocale = self.localeProvider()
            self.lastFetchedAt = self.clock()
        } else {
            self.clearLoadedState()
        }
    }
#endif
}

#if DEBUG
nonisolated enum SourcesCatalogDebugFixtures {
    static func syntheticSelfCID() -> String {
        "sha256:\(String(repeating: "a", count: 64))"
    }

    static func otherMacCID() -> String {
        "sha256:\(String(repeating: "b", count: 64))"
    }

    static func otherAndroidCID() -> String {
        "sha256:\(String(repeating: "c", count: 64))"
    }

    static func populated(
        stagedReviews: [SourcesCatalogPayload.StagedReview] = [],
        activeUploadsCount: Int = 0,
        devicesUnavailable: Bool = false
    ) -> SourcesCatalogPayload {
        let selfCID = Self.syntheticSelfCID()
        let macCID = Self.otherMacCID()
        let androidCID = Self.otherAndroidCID()
        return SourcesCatalogPayload(
            version: 1,
            waiting: .init(
                repairsCount: 1,
                stagedReviews: stagedReviews,
                activeUploadsCount: activeUploadsCount
            ),
            syncs: [
                .init(
                    slug: "email",
                    name: "email",
                    description: "Gmail and IMAP messages synced directly into your journal",
                    icon: "mail",
                    status: "connected",
                    statusLabel: "connected",
                    href: "/app/sources/email",
                    synonyms: ["gmail", "imap", "mail", "inbox"]
                ),
                .init(
                    slug: "granola",
                    name: "Granola",
                    description: "meeting notes synced from Granola",
                    icon: "file-text",
                    status: "attention",
                    statusLabel: "reconnect needed",
                    href: "/app/sources/granola",
                    synonyms: ["meetings", "notes", "transcripts"]
                ),
                .init(
                    slug: "plaud",
                    name: "Plaud",
                    description: "recordings and transcripts from Plaud devices",
                    icon: "mic",
                    status: "available",
                    statusLabel: "available",
                    href: "/app/sources/plaud",
                    synonyms: ["recorder", "audio", "transcripts"]
                ),
            ],
            categories: [
                .init(slug: "popular", label: "popular"),
                .init(slug: "journals", label: "journals"),
                .init(slug: "notes", label: "notes"),
                .init(slug: "ai", label: "AI chats"),
            ],
            importers: [
                .init(
                    slug: "day_one",
                    name: "Day One",
                    description: "entries, photos, and tags from a Day One JSON export",
                    icon: "book",
                    scopeLabel: "journals",
                    categories: ["popular", "journals"],
                    synonyms: ["diary", "journal", "entries"],
                    family: ["dayone"],
                    popular: true,
                    heavyDesktop: false,
                    hasGuide: true,
                    accept: ".zip,.json",
                    href: "/app/import/#guide/day_one"
                ),
                .init(
                    slug: "chatgpt",
                    name: "ChatGPT",
                    description: "conversations exported from OpenAI ChatGPT",
                    icon: "message-square",
                    scopeLabel: "AI chats",
                    categories: ["popular", "ai"],
                    synonyms: ["openai", "gpt", "conversations", "ai"],
                    family: ["chatgpt"],
                    popular: true,
                    heavyDesktop: false,
                    hasGuide: true,
                    accept: ".zip,.json",
                    href: "/app/import/#guide/chatgpt"
                ),
                .init(
                    slug: "google_takeout",
                    name: "Google Takeout",
                    description: "Google Keep notes and Blogger posts from a Takeout archive",
                    icon: "archive",
                    scopeLabel: "notes & blogs",
                    categories: ["popular", "notes"],
                    synonyms: ["keep", "blogger", "google"],
                    family: ["google keep", "blogger"],
                    popular: true,
                    heavyDesktop: false,
                    hasGuide: true,
                    accept: ".zip",
                    href: "/app/import/#guide/google_takeout"
                ),
                .init(
                    slug: "apple_health",
                    name: "Apple Health",
                    description: "workouts, sleep, and body metrics from an Apple Health export",
                    icon: "heart-pulse",
                    scopeLabel: "body & workouts",
                    categories: ["popular"],
                    synonyms: ["workouts", "sleep", "steps", "body"],
                    family: ["healthkit"],
                    popular: true,
                    heavyDesktop: true,
                    hasGuide: true,
                    accept: ".zip,.xml",
                    href: "/app/import/#guide/apple_health"
                ),
                .init(
                    slug: "old_blogs",
                    name: "old blogs",
                    description: "posts from WordPress, Blogger, Ghost, Medium, Substack, or Tumblr",
                    icon: "rss",
                    scopeLabel: "blogs",
                    categories: ["notes"],
                    synonyms: ["blog", "posts", "writing"],
                    family: ["wordpress", "blogger", "ghost", "medium", "substack", "tumblr"],
                    popular: false,
                    heavyDesktop: false,
                    hasGuide: true,
                    accept: ".xml,.zip,.json",
                    href: "/app/import/#guide/old_blogs"
                ),
            ],
            devices: devicesUnavailable ? [] : [
                .init(
                    clientID: selfCID,
                    label: "this iphone",
                    platform: "ios",
                    kind: "iphone",
                    lastSeenAt: "2026-12-04T17:00:00Z",
                    activeSources: ["audio", "location", "calendar"]
                ),
                .init(
                    clientID: macCID,
                    label: "MacBook Pro",
                    platform: "macos",
                    kind: "mac",
                    lastSeenAt: "2026-12-04T16:55:00Z",
                    activeSources: ["terminal", "browsers", "obsidian", "folders"]
                ),
                .init(
                    clientID: androidCID,
                    label: "Pixel 9",
                    platform: "android",
                    kind: "phone",
                    lastSeenAt: "2026-12-04T16:40:00Z",
                    activeSources: ["camera"]
                ),
            ],
            devicesUnavailable: devicesUnavailable,
            deviceSources: [
                .init(
                    slug: "audio",
                    name: "audio",
                    description: "ambient voice and meetings on your devices",
                    icon: "mic",
                    platforms: ["ios", "ipados", "android", "macos", "windows", "linux"],
                    scopeLabel: "all apps",
                    synonyms: ["microphone", "voice"],
                    activeOn: devicesUnavailable ? [] : [selfCID]
                ),
                .init(
                    slug: "terminal",
                    name: "terminal",
                    description: "shell sessions from Mac and Linux computers",
                    icon: "terminal",
                    platforms: ["macos", "linux"],
                    scopeLabel: "mac & linux",
                    synonyms: ["shell", "cli", "tmux"],
                    activeOn: devicesUnavailable ? [] : [macCID]
                ),
                .init(
                    slug: "browsers",
                    name: "browsers",
                    description: "pages you read in desktop browsers",
                    icon: "globe",
                    platforms: ["macos", "windows", "linux"],
                    scopeLabel: "mac, windows & linux",
                    synonyms: ["chrome", "firefox", "safari", "arc", "web"],
                    activeOn: devicesUnavailable ? [] : [macCID]
                ),
                .init(
                    slug: "camera",
                    name: "camera",
                    description: "photos from the solstone app on Android",
                    icon: "camera",
                    platforms: ["android"],
                    scopeLabel: "android",
                    synonyms: ["photos", "pictures", "android"],
                    activeOn: devicesUnavailable ? [] : [androidCID]
                ),
                .init(
                    slug: "watch",
                    name: "watch",
                    description: "voice notes from Apple Watch, Wear OS, or Garmin",
                    icon: "watch",
                    platforms: ["ios", "android"],
                    scopeLabel: "iphone & android",
                    synonyms: ["apple watch", "garmin", "wear os"],
                    activeOn: []
                ),
                .init(
                    slug: "obsidian",
                    name: "Obsidian",
                    description: "markdown notes from your Obsidian vault",
                    icon: "book-open",
                    platforms: ["ios", "ipados", "android", "macos", "windows", "linux"],
                    scopeLabel: "all apps",
                    synonyms: ["vault", "markdown", "notes"],
                    activeOn: devicesUnavailable ? [] : [macCID]
                ),
            ]
        )
    }

    static func singleReview() -> SourcesCatalogPayload {
        Self.populated(
            stagedReviews: [
                .init(
                    id: "20261204_140500",
                    source: "day_one",
                    displayName: "Day One",
                    fileName: "dayone-export.zip",
                    days: 42,
                    thoughts: 118,
                    href: "/app/import/20261204_140500"
                ),
            ]
        )
    }

    static func twoReviews() -> SourcesCatalogPayload {
        Self.populated(
            stagedReviews: [
                .init(
                    id: "20261204_140500",
                    source: "day_one",
                    displayName: "Day One",
                    fileName: "dayone-export.zip",
                    days: 42,
                    thoughts: 118,
                    href: "/app/import/20261204_140500"
                ),
                .init(
                    id: "20261204_150000",
                    source: "google_takeout",
                    displayName: "Google Takeout",
                    fileName: "takeout-20261204.zip",
                    days: nil,
                    thoughts: nil,
                    href: "/app/import/20261204_150000"
                ),
            ]
        )
    }
}
#endif
