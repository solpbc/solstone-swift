// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

private let watchGlowTapLog = Logger(subsystem: "app.solstone.swift", category: "watch-glow-tap")

/// The tap menu's shape. Its words live in the string catalog, keyed by each choice's full path.
nonisolated struct WatchGlowQuickNotes: Decodable, Sendable {
    let v: Int
    let categories: [Choice]

    nonisolated struct Choice: Decodable, Equatable, Sendable {
        let id: String
        let symbol: String
        /// Whether the catalog has a shorter label for the tile and back button.
        let tile: Bool?
        let dyn: String?
        /// Whether the catalog has a row label for an owner word; otherwise the word stands alone.
        let dynLabel: Bool?
        let choices: [Choice]?

        var isLeaf: Bool { self.choices == nil }
    }

    enum Field: String, CaseIterable {
        case label, tile, note, template, row
    }

    /// Catalog ids allow only lowercase letters and digits between dots, so `_` is dropped.
    static func messageID(_ path: [String], _ field: Field) -> String {
        let segments = path.map { $0.filter { $0 != "_" && $0 != "-" } }
        return (["ios", "glow", "watch", "note"] + segments + [field.rawValue]).joined(separator: ".")
    }

    static func resourceKey(_ path: [String], _ field: Field) -> String {
        "m" + self.messageID(path, field).utf8.map { String(format: "%02x", $0) }.joined()
    }

    static func text(_ path: [String], _ field: Field, _ arguments: String...) -> String {
        AppStrings.render(self.resourceKey(path, field), arguments)
    }

    /// The composed note is kept in the journal, so the catalog's invisible direction marks
    /// around the owner's word come off.
    static func composedNote(_ path: [String], word: String) -> String {
        self.text(path, .template, word)
            .filter { $0 != "\u{2068}" && $0 != "\u{2069}" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func loadBundled() throws -> WatchGlowQuickNotes {
        guard let url = WatchGlowArtBundle.resourceURL(name: "QuickNotes", ext: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(WatchGlowQuickNotes.self, from: data)
    }
}

nonisolated struct WatchGlowRecentNote: Codable, Equatable, Hashable, Sendable, Identifiable {
    let text: String
    let category: WatchGlowTappedCategory
    let parts: [String]
    let word: WatchGlowTappedWord?

    var id: String {
        let wordKey = self.word.map { "\($0.kind.rawValue):\($0.value)" } ?? ""
        return "\(self.category.rawValue)|\(self.parts.joined(separator: "/"))|\(wordKey)|\(self.text)"
    }
}

nonisolated struct WatchGlowTapSelection: Equatable, Sendable {
    let text: String
    let category: WatchGlowTappedCategory
    let parts: [String]
    let word: WatchGlowTappedWord?
    let viaRecent: Bool
}

nonisolated struct WatchGlowTapChoice: Identifiable, Equatable, Sendable {
    let id: String
    let canonicalID: String
    let displayLabel: String
    let tileLabel: String
    let symbol: String
    let note: String?
    let dynamicWord: GlowTypedWord?
    let sourceChoice: WatchGlowQuickNotes.Choice?
    let category: WatchGlowTappedCategory
    let canonicalParts: [String]

    var isLeaf: Bool { self.note != nil }
}

/// Manages tap-mode navigation, dynamic owner word splicing (`people`/`places`/`projects`),
/// confirmation text, tap ripple waves, and protected on-watch recent note storage.
@MainActor
@Observable
final class WatchGlowTapSession {
    static let maxRecentCount = 8

    private(set) var active = false
    private(set) var path: [WatchGlowQuickNotes.Choice] = []
    private(set) var recent: [WatchGlowRecentNote] = []
    private(set) var waves: [WatchGlowTapWave] = []
    private(set) var noteSeq = 0
    var confirmation: String?

    let catalogue: WatchGlowQuickNotes
    let wordsStore: WatchGlowWordsStore

    @ObservationIgnored private var observedPurgeGeneration: UInt64 = 0

    init(
        catalogue: WatchGlowQuickNotes? = nil,
        wordsStore: WatchGlowWordsStore
    ) {
        self.catalogue = (try? catalogue ?? WatchGlowQuickNotes.loadBundled())
            ?? WatchGlowQuickNotes(v: 1, categories: [])
        self.wordsStore = wordsStore
        self.observedPurgeGeneration = wordsStore.purgeGeneration
        self.loadRecentFromDisk()
    }

    var isAtRoot: Bool { self.path.isEmpty }

    var currentCategory: WatchGlowTappedCategory? {
        guard let rootID = self.path.first?.id else { return nil }
        return WatchGlowTappedCategory(rawValue: rootID)
    }

    var currentBackLabel: String? {
        guard let last = self.path.last else { return nil }
        if self.path.count == 1, let category = WatchGlowTappedCategory(rawValue: last.id) {
            return Self.localizedCategoryLabel(category)
        }
        return Self.shortLabel(last, path: self.path.map(\.id))
    }

    /// Computes the active menu choices with live owner words spliced at index 4 of any `dyn` node.
    /// Pure read-only: purge synchronization runs from lifecycle hooks and `WatchGlowTapPanel.onChange`.
    var choices: [WatchGlowTapChoice] {
        if self.path.isEmpty {
            return self.catalogue.categories.compactMap { categoryChoice in
                guard let category = WatchGlowTappedCategory(rawValue: categoryChoice.id) else {
                    return nil
                }
                let localized = Self.localizedCategoryLabel(category)
                return WatchGlowTapChoice(
                    id: "static:\(categoryChoice.id)",
                    canonicalID: categoryChoice.id,
                    displayLabel: localized,
                    tileLabel: localized,
                    symbol: categoryChoice.symbol,
                    note: nil,
                    dynamicWord: nil,
                    sourceChoice: categoryChoice,
                    category: category,
                    canonicalParts: [category.rawValue]
                )
            }
        }

        guard let current = self.path.last,
              let rootCategory = self.currentCategory
        else { return [] }

        let parentParts = self.path.map(\.id)
        let parentPathKey = parentParts.joined(separator: "/")
        let staticChoices = (current.choices ?? []).map { child -> WatchGlowTapChoice in
            let childParts = parentParts + [child.id]
            return WatchGlowTapChoice(
                id: "static:\(parentPathKey)/\(child.id)",
                canonicalID: child.id,
                displayLabel: WatchGlowQuickNotes.text(childParts, .label),
                tileLabel: Self.shortLabel(child, path: childParts),
                symbol: child.symbol,
                note: child.isLeaf ? WatchGlowQuickNotes.text(childParts, .note) : nil,
                dynamicWord: nil,
                sourceChoice: child,
                category: rootCategory,
                canonicalParts: childParts
            )
        }

        guard let dynKind = current.dyn else { return staticChoices }

        let dynamicWords = self.dynamicWords(for: dynKind)
        guard !dynamicWords.isEmpty else { return staticChoices }

        let dynamicSymbol = Self.symbol(forDynKind: dynKind)
        let dynamicChoices = dynamicWords.compactMap { typed -> WatchGlowTapChoice? in
            let display = typed.display.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { return nil }
            let composed = WatchGlowQuickNotes.composedNote(parentParts, word: display)
            guard !composed.isEmpty else { return nil }
            let rowLabel = current.dynLabel == true
                ? WatchGlowQuickNotes.text(parentParts, .row, display)
                : display
            return WatchGlowTapChoice(
                id: "dyn:\(typed.kind.rawValue):\(typed.word)",
                canonicalID: current.id,
                displayLabel: rowLabel,
                tileLabel: rowLabel,
                symbol: dynamicSymbol,
                note: composed,
                dynamicWord: typed,
                sourceChoice: nil,
                category: rootCategory,
                // Keep the canonical menu path in `parts`, the same in every language, without duplicating `word.value`.
                canonicalParts: parentParts
            )
        }

        let spliceIndex = min(4, staticChoices.count)
        var merged: [WatchGlowTapChoice] = []
        merged.reserveCapacity(staticChoices.count + dynamicChoices.count)
        merged.append(contentsOf: staticChoices.prefix(spliceIndex))
        merged.append(contentsOf: dynamicChoices)
        merged.append(contentsOf: staticChoices.dropFirst(spliceIndex))
        return merged
    }

    func syncWithWordsStore() {
        self.observedPurgeGeneration = self.wordsStore.purgeGeneration
        self.loadRecentFromDisk()
    }

    func enter() {
        self.syncWithWordsStore()
        self.active = true
        self.path = []
        self.confirmation = nil
    }

    func leave() {
        self.active = false
        self.path = []
        self.confirmation = nil
    }

    func endGlow() {
        self.leave()
        self.waves = []
    }

    func ripple(at point: CGPoint, time: TimeInterval) {
        self.waves.removeAll { time - $0.startMonotonic > 5.0 }
        self.waves.append(WatchGlowTapWave(origin: point, startMonotonic: time))
    }

    func back() {
        if !self.path.isEmpty {
            self.path.removeLast()
        }
    }

    /// Selects a menu item. Returns a `WatchGlowTapSelection` if it completed a note leaf, or
    /// `nil` if it descended into a submenu.
    @discardableResult
    func choose(_ item: WatchGlowTapChoice, commit: Bool = true) -> WatchGlowTapSelection? {
        if let noteText = item.note {
            let word = item.dynamicWord.map {
                WatchGlowTappedWord(
                    kind: $0.kind,
                    value: $0.display.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            let selection = WatchGlowTapSelection(
                text: noteText,
                category: item.category,
                parts: item.canonicalParts,
                word: word,
                viaRecent: false
            )
            if commit {
                self.recordSelection(selection)
            }
            return selection
        }
        if let sourceChoice = item.sourceChoice {
            self.path.append(sourceChoice)
        }
        return nil
    }

    @discardableResult
    func chooseRecent(_ item: WatchGlowRecentNote, commit: Bool = true) -> WatchGlowTapSelection {
        let selection = WatchGlowTapSelection(
            text: item.text,
            category: item.category,
            parts: item.parts,
            word: item.word,
            viaRecent: true
        )
        if commit {
            self.recordSelection(selection)
        }
        return selection
    }

    func commitSelection(_ selection: WatchGlowTapSelection) {
        self.recordSelection(selection)
    }

    private static func shortLabel(_ choice: WatchGlowQuickNotes.Choice, path: [String]) -> String {
        WatchGlowQuickNotes.text(path, choice.tile == true ? .tile : .label)
    }

    static func localizedCategoryLabel(_ category: WatchGlowTappedCategory) -> String {
        switch category {
        case .feel: AppStrings.ios_glow_watch_tap_feel()
        case .body: AppStrings.ios_glow_watch_tap_body()
        case .moment: AppStrings.ios_glow_watch_tap_moment()
        case .mind: AppStrings.ios_glow_watch_tap_mind()
        }
    }

    private func recordSelection(_ selection: WatchGlowTapSelection) {
        let entry = WatchGlowRecentNote(
            text: selection.text,
            category: selection.category,
            parts: selection.parts,
            word: selection.word
        )
        self.syncPurgeGenerationIfNeeded()
        self.recent.removeAll { $0 == entry }
        self.recent.insert(entry, at: 0)
        if self.recent.count > Self.maxRecentCount {
            self.recent = Array(self.recent.prefix(Self.maxRecentCount))
        }
        self.saveRecentToDisk()
        self.path = []
        self.noteSeq &+= 1
        self.confirmation = selection.text
    }

    private func syncPurgeGenerationIfNeeded() {
        let currentGen = self.wordsStore.purgeGeneration
        guard currentGen != self.observedPurgeGeneration else { return }
        self.observedPurgeGeneration = currentGen
        self.loadRecentFromDisk()
    }

    private func dynamicWords(for dynKind: String) -> [GlowTypedWord] {
        switch dynKind {
        case "people": self.wordsStore.people
        case "places": self.wordsStore.places
        case "projects": self.wordsStore.projects
        default: []
        }
    }

    private static func symbol(forDynKind dynKind: String) -> String {
        switch dynKind {
        case "people": "person.fill"
        case "places": "mappin.and.ellipse"
        case "projects": "folder"
        default: "sparkles"
        }
    }

    private func loadRecentFromDisk() {
        let url = self.wordsStore.recentFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            self.recent = []
            return
        }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([WatchGlowRecentNote].self, from: data)
        else {
            self.recent = []
            return
        }
        let valid = decoded.filter { note in
            !note.text.isEmpty && !note.parts.isEmpty && note.parts.first == note.category.rawValue
        }
        self.recent = Array(valid.prefix(Self.maxRecentCount))
    }

    private func saveRecentToDisk() {
        let url = self.wordsStore.recentFileURL
        var dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(self.recent)
            try data.write(
                to: url,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            watchGlowTapLog.error("watch glow recent save failed: \(String(describing: error), privacy: .public)")
        }
    }
}
