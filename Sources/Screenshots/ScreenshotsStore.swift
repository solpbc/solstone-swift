// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated private let screenshotsStoreLog = Logger(subsystem: "app.solstone.swift", category: "screenshots")

nonisolated struct ScreenshotsItem: Codable, Equatable, Sendable, Identifiable {
    var localIdentifier: String
    var created: Date
    var phase: ScreenshotsPhase
    var hash: String?
    var inFrozen: Bool
    var countedInProgress: Bool
    var exportAttempts: Int

    var id: String { self.localIdentifier }
}

nonisolated struct ScreenshotsDocument: Codable, Equatable, Sendable {
    var schema: Int = 1
    var everOn = false
    var enabled = false
    var paused = false
    var needsSpan = false
    /// Set when the owner turns the source on again, so what they choose next also covers what was
    /// still waiting. A new pairing asks how far back too, and what was waiting then still goes.
    /// It stays until the copies that choice leaves out are gone.
    var turnedOnAgain: Bool?
    /// Set on a new pairing until held/orphaned copies from the earlier journal have been dropped
    /// from the transfer queue. Omitted from disk when nil.
    var dropHeldCopiesOwed: Bool? = nil
    var fullAccessWasHeld = false
    var pauseWindows: [ScreenshotsPauseWindow] = []
    var changeToken: Data?
    /// The start of what the owner chose at the last confirm. A screenshot the source has
    /// not seen and that was taken before it stays out when Photos reports a change to it.
    var liveFloor: Date?
    var lastChecked: Date?
    /// What the journal paired now has is the items in `.delivered`. A new pairing drops them.
    var items: [ScreenshotsItem] = []
    var progressDone = 0
    var progressTotal = 0
    var selectedSpan: ScreenshotsSpan = .last30Days
    var countedSpan: ScreenshotsSpan?
    var countedIDs: [String] = []
    /// Where that count began, until a confirm uses it. The day can change in between.
    var countedStart: Date?
    /// Where Photos' changes stood just before that count, until the first confirm uses it.
    var countedToken: Data?
    var countFailed = false
    var isCounting = false

    var deliveredLocalIDs: Set<String> {
        Set(self.items.filter { $0.phase == .delivered }.map(\.localIdentifier))
    }

    func hasDelivered(hash: String) -> Bool {
        self.items.contains { $0.phase == .delivered && $0.hash == hash }
    }
}

@MainActor
final class ScreenshotsStore {
    let fileURL: URL
    private let fileManager: FileManager
    var document = ScreenshotsDocument()
    /// What the file holds now, as last loaded or written.
    private var persisted: ScreenshotsDocument?

    /// What opening the file gave. `document` is empty for all but `loaded`.
    enum Opened: Equatable {
        /// There was no file.
        case new
        case loaded
        /// It is there and can't be read now, as before the phone's first unlock. Nothing is saved
        /// over it, and `load()` tries again.
        case notNow
        /// It isn't a list this app can read. It stays as it is until the owner makes a new choice.
        case damaged
    }

    private(set) var opened = Opened.new
    /// The file is behind `document`: the last save didn't work.
    private(set) var saveFailed = false
    private var startsOver = false

    init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        self.load()
    }

    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("Screenshots", isDirectory: true).appendingPathComponent("state.json")
    }

    func load() {
        let data: Data
        do {
            data = try Data(contentsOf: self.fileURL)
        } catch {
            self.opened = Self.isMissing(error) ? .new : .notNow
            return
        }
        guard let document = try? JSONDecoder().decode(ScreenshotsDocument.self, from: data),
              document.schema == 1
        else {
            screenshotsStoreLog.error("screenshots record is not one this app can read")
            self.opened = .damaged
            return
        }
        self.document = document
        self.persisted = document
        self.opened = .loaded
    }

    /// The owner made a new choice, so a damaged file no longer has to stay where it is.
    func startOver() {
        self.startsOver = true
    }

    private func setAsideDamagedFile() throws {
        let aside = self.fileURL.deletingLastPathComponent()
            .appendingPathComponent("state-unread-\(Int(Date().timeIntervalSince1970)).json")
        do {
            try self.fileManager.moveItem(at: self.fileURL, to: aside)
        } catch where Self.isMissing(error) {
            // Gone since it was opened. There is nothing to keep.
        }
        self.opened = .new
    }

    private static func isMissing(_ error: any Error) -> Bool {
        guard let code = (error as? CocoaError)?.code else { return false }
        return code == .fileReadNoSuchFile || code == .fileNoSuchFile
    }

    /// Photos reports a change for every edit, sync and new photo, and each one moves the
    /// check time and the change token. Routine small deltas keep the token in memory so
    /// live library chatter does not rewrite the file; expiry rescans, large deltas, and
    /// app backgrounding pass `persistingToken: true` so the advanced token survives relaunch.
    func save(persistingToken: Bool = false) {
        guard self.opened != .notNow, self.opened != .damaged || self.startsOver else { return }
        if var unchanged = self.persisted {
            unchanged.lastChecked = self.document.lastChecked
            if !persistingToken {
                unchanged.changeToken = self.document.changeToken
            }
            if unchanged == self.document {
                self.saveFailed = false
                return
            }
        }
        do {
            try self.fileManager.createDirectory(
                at: self.fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(self.document)
            if self.opened == .damaged { try self.setAsideDamagedFile() }
            try data.write(to: self.fileURL, options: .atomic)
            self.persisted = self.document
            self.saveFailed = false
            try? self.fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: self.fileURL.path
            )
            var written = self.fileURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? written.setResourceValues(values)
        } catch {
            self.saveFailed = true
            screenshotsStoreLog.error("screenshots record write failed")
        }
    }
}
