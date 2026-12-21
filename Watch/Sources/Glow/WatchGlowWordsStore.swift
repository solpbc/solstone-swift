// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

private let watchGlowWordsLog = Logger(subsystem: "app.solstone.swift", category: "watch-glow-words")

/// Persists and exposes the owner's typed glow words and confirmed contact portraits on Apple Watch.
/// Uses `.completeFileProtectionUntilFirstUserAuthentication` so WatchConnectivity deliveries while
/// locked on the charger succeed, and purges cleanly on clear sentinel, pairing change, or live withdrawal.
@MainActor
@Observable
final class WatchGlowWordsStore {
    static let guideSeenKey = "watch.glow.guide.seen"
    private static let cacheFileName = "words.sgw"
    private static let recentFileName = "recent.json"

    private(set) var rev: String?
    private(set) var purgeGeneration: UInt64 = 0
    private(set) var allWords: [GlowTypedWord] = []
    private(set) var people: [GlowTypedWord] = []
    private(set) var places: [GlowTypedWord] = []
    private(set) var projects: [GlowTypedWord] = []
    private(set) var things: [GlowTypedWord] = []

    @ObservationIgnored private var portraitsByWord: [String: Data] = [:]
    @ObservationIgnored private let directoryURL: URL
    @ObservationIgnored private let defaults: UserDefaults

    init(
        directoryURL: URL = URL.applicationSupportDirectory.appendingPathComponent("WatchGlowWords", isDirectory: true),
        defaults: UserDefaults = .standard
    ) {
        self.directoryURL = directoryURL
        self.defaults = defaults
        self.loadCached()
    }

    var cacheFileURL: URL {
        self.directoryURL.appendingPathComponent(Self.cacheFileName, isDirectory: false)
    }

    var recentFileURL: URL {
        self.directoryURL.appendingPathComponent(Self.recentFileName, isDirectory: false)
    }

    func portraitData(for normalizedWord: String) -> Data? {
        self.portraitsByWord[normalizedWord.lowercased()]
    }

    /// Processes a WatchConnectivity `glow_words` file transfer. Corrupt or oversized files remove
    /// only the scratch file and leave any prior verified cache intact.
    @discardableResult
    func receiveFile(at scratchURL: URL) -> Bool {
        defer { try? FileManager.default.removeItem(at: scratchURL) }
        guard let raw = try? Data(contentsOf: scratchURL),
              raw.count <= GlowTypedWordsPayload.maxBinaryBytes,
              let decoded = try? GlowTypedWordsBinaryCodec.decode(raw)
        else {
            watchGlowWordsLog.warning("watch glow words rejected corrupt or oversized transfer")
            return false
        }
        switch decoded {
        case .clear:
            self.purge(clearGuideSeen: true)
            return true
        case let .snapshot(payload):
            do {
                try self.persist(raw)
                self.apply(payload)
                return true
            } catch {
                watchGlowWordsLog.error("watch glow words write failed: \(String(describing: error), privacy: .public)")
                return false
            }
        }
    }

    func handlePairingIdentityChanged(previous: String?, current: String?) {
        if current == nil {
            self.purge(clearGuideSeen: true)
        } else if let previous, previous != current {
            self.purge(clearGuideSeen: true)
        }
    }

    func handleConfirmedGlowWithdrawal() {
        self.purge(clearGuideSeen: true)
    }

    func purge(clearGuideSeen: Bool) {
        try? FileManager.default.removeItem(at: self.cacheFileURL)
        try? FileManager.default.removeItem(at: self.recentFileURL)
        self.purgeGeneration &+= 1
        self.rev = nil
        self.allWords = []
        self.people = []
        self.places = []
        self.projects = []
        self.things = []
        self.portraitsByWord = [:]
        if clearGuideSeen {
            self.defaults.removeObject(forKey: Self.guideSeenKey)
        }
    }

    private func loadCached() {
        guard FileManager.default.fileExists(atPath: self.cacheFileURL.path) else { return }
        guard let raw = try? Data(contentsOf: self.cacheFileURL),
              let decoded = try? GlowTypedWordsBinaryCodec.decode(raw),
              case let .snapshot(payload) = decoded
        else {
            try? FileManager.default.removeItem(at: self.cacheFileURL)
            return
        }
        self.apply(payload)
    }

    private func persist(_ binaryData: Data) throws {
        var directory = self.directoryURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        try binaryData.write(
            to: self.cacheFileURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    private func apply(_ payload: GlowTypedWordsPayload) {
        self.rev = payload.rev
        self.allWords = payload.words
        var people: [GlowTypedWord] = []
        var places: [GlowTypedWord] = []
        var projects: [GlowTypedWord] = []
        var things: [GlowTypedWord] = []
        var portraits: [String: Data] = [:]
        for item in payload.words {
            switch item.kind {
            case .person:
                people.append(item)
                if let photo = item.photo {
                    portraits[item.word] = photo
                }
            case .place:
                places.append(item)
            case .project:
                projects.append(item)
            case .thing:
                things.append(item)
            }
        }
        self.people = people
        self.places = places
        self.projects = projects
        self.things = things
        self.portraitsByWord = portraits
    }
}
