// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest

nonisolated final class WatchGlowTapAndCatalogueTests: XCTestCase {
    private static let sampleRev = "cb746174c6d42978cfc1a322230c055f7c2dd4b4642e23fdde3c22b3bbdfb917"

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-glow-tap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testBundledQuickNotesSatisfiesStructuralAndWireInvariants() throws {
        let catalogue = try WatchGlowQuickNotes.loadBundled()
        XCTAssertEqual(catalogue.v, 1)
        XCTAssertEqual(
            catalogue.categories.map(\.id),
            ["feel", "body", "moment", "mind"],
            "root categories must stay in fixed canonical order"
        )

        var dynNodes: [WatchGlowQuickNotes.Choice] = []
        var leafCount = 0
        var messageIDs: Set<String> = []

        // A missing catalog entry renders as its own key.
        @discardableResult
        func resolved(_ path: [String], _ field: WatchGlowQuickNotes.Field, _ word: String? = nil) throws -> String {
            XCTAssertTrue(
                messageIDs.insert(WatchGlowQuickNotes.messageID(path, field)).inserted,
                "two choices share \(WatchGlowQuickNotes.messageID(path, field))"
            )
            let text = word.map { WatchGlowQuickNotes.text(path, field, $0) } ?? WatchGlowQuickNotes.text(path, field)
            XCTAssertFalse(text.isEmpty)
            XCTAssertNotEqual(text, WatchGlowQuickNotes.resourceKey(path, field), "no words for \(path) \(field)")
            if let word { XCTAssertTrue(text.contains(word)) }
            return text
        }

        func walk(_ node: WatchGlowQuickNotes.Choice, category: WatchGlowTappedCategory, path: [String]) throws {
            let nextPath = path + [node.id]
            if let dyn = node.dyn {
                dynNodes.append(node)
                XCTAssertTrue(["people", "places", "projects"].contains(dyn))
                XCTAssertFalse(node.isLeaf)
                try resolved(nextPath, .template, "Maya")
                if node.dynLabel == true { try resolved(nextPath, .row, "Maya") }
            }
            // The four roots use their own category labels.
            if !path.isEmpty { try resolved(nextPath, .label) }
            if node.tile == true { try resolved(nextPath, .tile) }
            if node.isLeaf {
                leafCount += 1
                let noteText = try resolved(nextPath, .note)
                let envelope = WatchGlowTappedNoteEnvelope(
                    id: UUID().uuidString.lowercased(),
                    sessionID: UUID().uuidString.lowercased(),
                    windowIndex: 0,
                    openedAt: "2026-12-20T10:00:00.000-07:00",
                    tappedAt: "2026-12-20T10:00:05.000-07:00",
                    atMs: 5_000,
                    text: noteText,
                    category: category,
                    parts: nextPath,
                    word: nil,
                    viaRecent: false
                )
                try WatchGlowRelayValidator.validateNote(envelope)
            }
            for child in node.choices ?? [] {
                try walk(child, category: category, path: nextPath)
            }
        }

        for root in catalogue.categories {
            let category = try XCTUnwrap(WatchGlowTappedCategory(rawValue: root.id))
            try walk(root, category: category, path: [])
        }
        XCTAssertEqual(dynNodes.count, 6, "all 6 dynamic owner-word nodes must be preserved")
        XCTAssertGreaterThan(leafCount, 50)
    }

    @MainActor
    func testSceneAlternatorAlternatesStarsAndGardenWithoutPicker() throws {
        let suite = "watch-glow-scene-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let alternator = WatchGlowSceneAlternator(defaults: defaults)
        XCTAssertEqual(alternator.peekNextScene(), .stars)
        XCTAssertEqual(alternator.nextScene(), .stars)
        XCTAssertEqual(alternator.peekNextScene(), .garden)
        XCTAssertEqual(alternator.nextScene(), .garden)
        XCTAssertEqual(alternator.nextScene(), .stars)
        XCTAssertEqual(alternator.nextScene(), .garden)
    }

    @MainActor
    func testTapSessionSplicesOwnerWordsDisambiguatesCollisionsPersistsRecentAndPurgesCleanly() throws {
        let root = try self.scratch()
        let suite = "watch-glow-tap-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let wordsDir = root.appendingPathComponent("WatchGlowWords", isDirectory: true)
        let store = WatchGlowWordsStore(directoryURL: wordsDir, defaults: defaults)

        // Include an owner person whose label collides with static `"family"` and a place `"home"`
        // to verify SwiftUI row IDs never collide and dynamic words never duplicate in `parts`.
        let payload = try GlowTypedWordsPayload(
            rev: Self.sampleRev,
            words: [
                GlowTypedWord(word: "maya", kind: .person, display: "Maya"),
                GlowTypedWord(word: "family", kind: .person, display: "Family"),
                GlowTypedWord(word: "santa fe", kind: .place, display: "Santa Fe"),
                GlowTypedWord(word: "home", kind: .place, display: "Home"),
                GlowTypedWord(word: "boat build", kind: .project, display: "Boat Build"),
            ]
        )
        let transferFile = root.appendingPathComponent("words.sgw")
        try GlowTypedWordsBinaryCodec.encode(payload).write(to: transferFile)
        XCTAssertTrue(store.receiveFile(at: transferFile))

        let session = WatchGlowTapSession(wordsStore: store)
        session.enter()
        XCTAssertTrue(session.recent.isEmpty, "production catalogue must ship with zero recent seed")

        // Navigate moment -> with ... (people dyn node).
        let momentChoice = try XCTUnwrap(session.choices.first { $0.canonicalID == "moment" })
        XCTAssertNil(session.choose(momentChoice))
        let withChoice = try XCTUnwrap(session.choices.first { $0.sourceChoice?.dyn == "people" })
        XCTAssertNil(session.choose(withChoice))

        let withChoices = session.choices
        // Index 4 is the first spliced owner person.
        XCTAssertEqual(withChoices[4].dynamicWord?.word, "maya")
        XCTAssertEqual(withChoices[5].dynamicWord?.word, "family")
        // Verify unique SwiftUI row IDs across static `"family"` and dynamic person `"family"`.
        XCTAssertEqual(Set(withChoices.map(\.id)).count, withChoices.count)

        let selection = try XCTUnwrap(session.choose(withChoices[4]))
        XCTAssertEqual(selection.category, .moment)
        XCTAssertEqual(selection.parts.first, "moment")
        XCTAssertFalse(selection.parts.contains("maya"), "dynamic word must not be duplicated in parts")
        XCTAssertFalse(selection.parts.contains("Maya"))
        XCTAssertEqual(selection.word, WatchGlowTappedWord(kind: .person, value: "Maya"))
        XCTAssertFalse(selection.viaRecent)
        XCTAssertTrue(selection.text.contains("Maya"))
        // A dyn node without `dynLabel` shows the owner word alone; one with it composes the row.
        XCTAssertEqual(withChoices[4].displayLabel, "Maya")
        let bundled = try WatchGlowQuickNotes.loadBundled()
        let labelledPair = bundled.categories.lazy.compactMap { root in
            root.choices?.first { $0.dynLabel == true }.map { (root, $0) }
        }.first
        let (labelledRoot, labelledParent) = try XCTUnwrap(labelledPair)
        let rootChoice = try XCTUnwrap(session.choices.first { $0.canonicalID == labelledRoot.id })
        XCTAssertNil(session.choose(rootChoice))
        let labelled = try XCTUnwrap(session.choices.first { $0.sourceChoice?.id == labelledParent.id })
        XCTAssertNil(session.choose(labelled))
        let labelledRow = try XCTUnwrap(session.choices.first { $0.dynamicWord?.word == "maya" })
        XCTAssertEqual(
            labelledRow.displayLabel,
            WatchGlowQuickNotes.text([labelledRoot.id, labelledParent.id], .row, "Maya")
        )
        XCTAssertNotEqual(labelledRow.displayLabel, "Maya")
        session.leave()

        let envelope = WatchGlowTappedNoteEnvelope(
            id: UUID().uuidString.lowercased(),
            sessionID: UUID().uuidString.lowercased(),
            windowIndex: 0,
            openedAt: "2026-12-20T10:00:00.000-07:00",
            tappedAt: "2026-12-20T10:00:03.000-07:00",
            atMs: 3_000,
            text: selection.text,
            category: selection.category,
            parts: selection.parts,
            word: selection.word,
            viaRecent: selection.viaRecent
        )
        try WatchGlowRelayValidator.validateNote(envelope)

        // Verify recent.json persisted under WatchGlowWords/ with backup exclusion.
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.recentFileURL.path))
        let dirValues = try store.recentFileURL.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirValues.isExcludedFromBackup, true)
        XCTAssertEqual(session.recent.count, 1)

        // Replay recent entry -> marks viaRecent = true and preserves structured word & parts.
        let recentReplay = session.chooseRecent(try XCTUnwrap(session.recent.first))
        XCTAssertTrue(recentReplay.viaRecent)
        XCTAssertEqual(recentReplay.word, selection.word)
        XCTAssertEqual(recentReplay.parts, selection.parts)

        // Reload fresh session from disk -> sees persisted recent entry.
        let reloaded = WatchGlowTapSession(wordsStore: store)
        XCTAssertEqual(reloaded.recent.count, 1)

        // Purge words store -> deletes recent.json AND clears in-memory WatchGlowTapSession recents!
        defaults.set(true, forKey: WatchGlowWordsStore.guideSeenKey)
        store.purge(clearGuideSeen: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.recentFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.cacheFileURL.path))
        XCTAssertFalse(defaults.bool(forKey: WatchGlowWordsStore.guideSeenKey))

        session.enter()
        XCTAssertTrue(session.recent.isEmpty, "in-memory recents must clear immediately after wordsStore purge")
    }
}
