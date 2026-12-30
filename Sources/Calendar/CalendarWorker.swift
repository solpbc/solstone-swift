// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated private let calendarWorkerLog = Logger(subsystem: "app.solstone.swift", category: "calendar")

/// What a routine check found: the settings it leaves, the record entries it writes and the
/// files it queues.
nonisolated struct CalendarCheckOutcome: Sendable {
    let document: CalendarSourceDocument
    let upserts: [String: CalendarSentEntry]
    let files: [CalendarPendingFile]
    let noteCount: Int
}

/// One step of a confirmed import.
nonisolated struct CalendarImportBatch: Sendable {
    let files: [CalendarPendingFile]
    let upserts: [String: CalendarSentEntry]
    let recent: [CalendarRecentNote]
    let cursor: Int
    let finished: Bool
}

/// What switching calendars off cancels: the settings without those notes in their imports, the queued files to
/// take back, the files that carry on what other calendars had in them, and the record without what never arrived.
nonisolated struct CalendarSwitchOff: Sendable {
    var document: CalendarSourceDocument
    var cancelled: [UUID] = []
    var files: [CalendarPendingFile] = []
    var upserts: [String: CalendarSentEntry] = [:]
}

/// What a queued note says about where it came from.
nonisolated private struct CalendarWaitingNote: Decodable {
    let event: String
    let occurrence: String?
    let calendar: String?
    let account: String?
    let change: CalendarNoteChange

    var identity: CalendarIdentity {
        CalendarIdentity(event: self.event, occurrence: self.occurrence)
    }

    func names(_ calendar: CalendarFollowRecord) -> Bool {
        calendar.title == self.calendar
            && calendar.accountName.trimmingCharacters(in: .whitespacesAndNewlines) == (self.account ?? "")
    }
}

/// Does the calendar source's heavy work away from the main actor: every read, building every
/// note and file, counting and freezing imports, and reading and writing the frozen sets. It
/// owns its reader, and with it its own event store. The engine on the main actor keeps only
/// what the screens show and the step it commits.
actor CalendarWorker {
    nonisolated struct Settings: Sendable {
        var pageYears: Int?
        var removalConfirmationSeconds: Int64
        var lookBackDays: Int
    }

    private let reader: any CalendarEventReading
    private let importsURL: URL
    private let settings: Settings
    private var frozenCache: [String: CalendarFrozenImport] = [:]

    init(reader: any CalendarEventReading, importsURL: URL, settings: Settings) {
        self.reader = reader
        self.importsURL = importsURL
        self.settings = settings
    }

    // MARK: setup

    /// Reads the span across the followed calendars, freezes what the import will send and
    /// returns the settings with the counted import in them. Nothing is sent.
    ///
    /// With `calendarIDs`, exactly those calendars are on. Without, each calendar keeps the
    /// switch the owner left it at, and a calendar not seen before starts off: the owner
    /// switches on the calendars they want.
    func countSetup(
        document input: CalendarSourceDocument,
        span: CalendarSpanChoice,
        calendarIDs: Set<String>?,
        now: Date,
        timeZone: TimeZone
    ) throws -> CalendarSourceDocument {
        let noticed = CalendarWire.wholeSeconds(now)
        var document = input
        document.imports.removeAll { $0.kind == .setup && !$0.confirmed }
        let spanStart = span.start(now: now, timeZone: timeZone)
        document.span = span
        document.spanStart = CalendarWire.wholeSeconds(spanStart)
        document.setupAt = noticed
        // A calendar iOS lists anew keeps its key and its switch, as in a routine check.
        let live = try self.reconcileCalendars(&document)
        let earlier = Dictionary(document.calendars.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        // A nil selection discovers what is available now, including after re-pairing.
        if let calendarIDs, !calendarIDs.isSubset(of: live.map(\.identifier)) { throw CalendarReadError.incomplete }
        document.calendars = live.map { info in
            CalendarFollowRecord(
                key: earlier[info.identifier]?.key ?? UUID().uuidString,
                identifier: info.identifier,
                accountName: info.accountName,
                title: info.title,
                isBirthdays: info.isBirthdays,
                followed: calendarIDs.map { $0.contains(info.identifier) } ?? earlier[info.identifier]?.followed ?? false,
                present: true
            )
        }
        let events = try self.read(
            document.calendars.filter(\.followed),
            from: spanStart,
            to: Self.readEnd(now: now, timeZone: timeZone),
            birthdayFloor: Self.birthdayFloor(document, timeZone: timeZone)
        )
        let sightings = self.gather(events, calendars: document.calendars, timeZone: timeZone)
        var lines: [CalendarFrozenLine] = []
        var skips: [String: CalendarSentEntry] = [:]
        for key in sightings.keys.sorted(by: CalendarWire.precedes) {
            let sighting = sightings[key]!
            guard let content = try self.content(of: sighting.winner, identity: sighting.identity, timeZone: timeZone) else {
                continue
            }
            let changedAt = CalendarSourceEngine.changedAt(
                lastModified: sighting.winner.event.lastModified,
                created: sighting.winner.event.created,
                previous: nil,
                now: now,
                lastNoticed: document.lastNoticed
            )
            let line = CalendarNoteLine(change: .added, changedAt: CalendarWireInstant(seconds: changedAt, timeZone: timeZone), content: content)
            var entry = CalendarSentEntry(identity: sighting.identity)
            entry.holders = sighting.holderKeys
            if let problem = CalendarNoteValidator.problem(with: line) {
                calendarWorkerLog.error("calendar note skipped: \(String(describing: problem), privacy: .public)")
                entry.skipped = content.fingerprint
                skips[key] = entry
                continue
            }
            Self.recordSent(&entry, line: line, winner: sighting.winner)
            lines.append(Self.frozenLine(line, entry: entry, baseline: nil, kind: .added))
        }
        let frozen = Self.freeze(lines, sightings: [:], skips: skips)
        let id = UUID().uuidString
        try self.writeFrozen(frozen, id: id)
        document.imports.append(CalendarImportRecord(
            id: id,
            kind: .setup,
            confirmed: false,
            count: lines.count,
            fileCount: frozen.files.count,
            cursor: 0,
            frozenAt: noticed,
            selection: document.calendars.filter { $0.followed && $0.present }.map(\.identifier).sorted()
        ))
        calendarWorkerLog.notice("calendar setup counted notes=\(lines.count, privacy: .public)")
        return document
    }

    /// The versions the setup count found failing the contract, recorded once it is confirmed.
    func skips(importID: String) throws -> [String: CalendarSentEntry] {
        try self.frozen(id: importID)?.skips ?? [:]
    }

    // MARK: a calendar switched on after setup

    /// Counts a calendar switched on after setup over the setup span. Identities the record
    /// lacks go out as `added`, identities whose fingerprint changed as `changed`, and the rest
    /// send nothing. `nil` when there is nothing to count.
    func countCalendar(
        document input: CalendarSourceDocument,
        key: String,
        record: [String: CalendarSentEntry],
        now: Date,
        timeZone: TimeZone
    ) throws -> CalendarSourceDocument? {
        guard let spanStartSeconds = input.spanStart,
              let calendar = input.calendars.first(where: { $0.key == key && $0.present && $0.followed })
        else {
            return nil
        }
        let noticed = CalendarWire.wholeSeconds(now)
        var document = input
        let events = try self.read(
            [calendar],
            from: Date(timeIntervalSince1970: TimeInterval(spanStartSeconds)),
            to: Self.readEnd(now: now, timeZone: timeZone),
            birthdayFloor: Self.birthdayFloor(document, timeZone: timeZone)
        )
        let sightings = self.gather(events, calendars: document.calendars, timeZone: timeZone)
        let liveKeys = Set(document.calendars.filter(\.present).map(\.key))
        let importing = Self.importingKeys(document)
        var lines: [CalendarFrozenLine] = []
        var seenOnly: [String: [String]] = [:]
        var skips: [String: CalendarSentEntry] = [:]
        for identityKey in sightings.keys.sorted(by: CalendarWire.precedes) {
            let sighting = sightings[identityKey]!
            let old = record[identityKey]
            // Another followed calendar's copy wins; this calendar only holds it too.
            if let old, old.wasSent, !old.removed, let winnerKey = old.winner, winnerKey != key,
               let winner = document.calendars.first(where: { $0.key == winnerKey }),
               winner.present, winner.followed, !importing.contains(winnerKey),
               CalendarSourceEngine.calendarPrecedes(winner, calendar)
            {
                seenOnly[identityKey] = [key]
                continue
            }
            guard let content = try self.content(of: sighting.winner, identity: sighting.identity, timeZone: timeZone) else {
                continue
            }
            let fingerprint = content.fingerprint
            let change: CalendarNoteChange?
            if old?.skipped == fingerprint {
                change = nil
            } else if let old, old.wasSent, !old.removed {
                change = old.fingerprint == fingerprint ? nil : .changed
            } else {
                change = .added
            }
            guard let change else {
                seenOnly[identityKey] = [key]
                continue
            }
            let changedAt = CalendarSourceEngine.changedAt(
                lastModified: sighting.winner.event.lastModified,
                created: sighting.winner.event.created,
                previous: old?.changedAt,
                now: now,
                lastNoticed: document.lastNoticed
            )
            let line = CalendarNoteLine(change: change, changedAt: CalendarWireInstant(seconds: changedAt, timeZone: timeZone), content: content)
            var entry = old ?? CalendarSentEntry(identity: sighting.identity)
            entry.holders = Self.holders(old?.holders ?? [], adding: [key], liveKeys: liveKeys)
            if let problem = CalendarNoteValidator.problem(with: line) {
                calendarWorkerLog.error("calendar note skipped: \(String(describing: problem), privacy: .public)")
                entry.skipped = fingerprint
                skips[identityKey] = entry
                continue
            }
            let kind: CalendarRecentKind = change == .added ? .added : Self.changeKind(old: old, content: content)
            Self.recordSent(&entry, line: line, winner: sighting.winner)
            lines.append(Self.frozenLine(line, entry: entry, baseline: old?.changedAt, kind: kind))
        }
        let frozen = Self.freeze(lines, sightings: seenOnly, skips: skips)
        let id = UUID().uuidString
        try self.writeFrozen(frozen, id: id)
        document.imports.removeAll { $0.kind == .calendar(key: key) && !$0.confirmed }
        document.imports.append(CalendarImportRecord(
            id: id,
            kind: .calendar(key: key),
            confirmed: false,
            count: lines.count,
            fileCount: frozen.files.count,
            cursor: 0,
            frozenAt: noticed
        ))
        return document
    }

    /// What confirming a calendar's import writes to the record: its skipped versions, and the
    /// calendar as a holder of every identity it holds, whether or not a note for it has gone
    /// yet, so a deletion from another calendar is not taken for a removal. A sighting clears a
    /// first miss, as a routine sighting does.
    func confirmUpserts(
        importID: String,
        calendarKey: String,
        record: [String: CalendarSentEntry],
        liveKeys: Set<String>
    ) throws -> [String: CalendarSentEntry] {
        let frozen = try self.frozen(id: importID)
        var upserts = frozen?.skips ?? [:]
        var sightings = frozen?.sightings ?? [:]
        for file in frozen?.files ?? [] {
            for line in file.lines {
                sightings[line.line.identity.key, default: []].append(calendarKey)
            }
        }
        for (identityKey, keys) in sightings {
            guard let current = upserts[identityKey] ?? record[identityKey] else { continue }
            var entry = current
            entry.holders = Self.holders(entry.holders, adding: keys, liveKeys: liveKeys)
            entry.firstMissingAt = nil
            if entry != current {
                upserts[identityKey] = entry
            }
        }
        return upserts
    }

    // MARK: imports

    /// The next files of a confirmed import, at most `room` of them. `nil` when its frozen set
    /// is gone or damaged. Throws when it can't be read just now.
    func importBatch(
        _ importRecord: CalendarImportRecord,
        record: [String: CalendarSentEntry],
        room: Int,
        timeZone: TimeZone
    ) throws -> CalendarImportBatch? {
        guard let frozen = try self.frozen(id: importRecord.id) else { return nil }
        var cursor = importRecord.cursor
        var files: [CalendarPendingFile] = []
        var upserts: [String: CalendarSentEntry] = [:]
        var recent: [CalendarRecentNote] = []
        while files.count < room, cursor < frozen.files.count {
            var kept: [CalendarFiledLine] = []
            for frozenLine in frozen.files[cursor].lines {
                let key = frozenLine.line.identity.key
                let current = upserts[key] ?? record[key]
                // The record moved on since the freeze: a newer version was already sent. A new
                // pairing empties the record, and then nothing has been.
                guard current == nil || current?.changedAt == frozenLine.baseline else {
                    // This calendar holds it too, so switching the other one off leaves it.
                    if var current, !Set(frozenLine.entry.holders).isSubset(of: current.holders) {
                        current.holders = Array(Set(current.holders).union(frozenLine.entry.holders)).sorted()
                        upserts[key] = current
                    }
                    continue
                }
                var entry = frozenLine.entry
                if let current {
                    entry.holders = Array(Set(current.holders).union(entry.holders)).sorted()
                }
                upserts[key] = entry
                kept.append(frozenLine.line)
                recent.append(frozenLine.recent)
            }
            cursor += 1
            if !kept.isEmpty {
                files.append(CalendarPendingFile(file: CalendarNoteFiles.file(kept), timeZoneIdentifier: timeZone.identifier))
            }
        }
        return CalendarImportBatch(
            files: files,
            upserts: upserts,
            recent: recent,
            cursor: cursor,
            finished: cursor >= frozen.files.count
        )
    }

    // MARK: calendars switched off

    /// Cancels every confirmed note that has not gone out and that only calendars now off hold. An event another
    /// followed calendar holds too stays. Throws while an import can't be read. Sets it wrote by then are in no settings.
    func switchOff(
        document: CalendarSourceDocument,
        record: [String: CalendarSentEntry],
        waiting: [CalendarWaitingFile]
    ) throws -> CalendarSwitchOff {
        var result = CalendarSwitchOff(document: document)
        let known = Set(document.calendars.map(\.key))
        let off = Set(document.calendars.filter { !$0.followed }.map(\.key))
        func isOff(_ holders: [String]) -> Bool {
            let holders = holders.filter(known.contains)
            return !holders.isEmpty && holders.allSatisfy(off.contains)
        }

        for (index, old) in document.imports.enumerated().reversed() where old.confirmed {
            guard let frozen = try self.frozen(id: old.id) else { continue }
            let left = frozen.files.dropFirst(old.cursor)
            let files = left
                .map { CalendarFrozenFile(lines: $0.lines.filter { !isOff($0.entry.holders) }) }
                .filter { !$0.lines.isEmpty }
            let count = files.reduce(0) { $0 + $1.lines.count }
            guard count < left.reduce(0, { $0 + $1.lines.count }) else { continue }
            guard count > 0 else {
                result.document.imports.remove(at: index)
                continue
            }
            // Under its own id, so the settings point at the old set or the new one and never at half of each.
            let id = UUID().uuidString
            try self.writeFrozen(CalendarFrozenImport(files: files, sightings: [:], skips: [:]), id: id)
            result.document.imports[index] = CalendarImportRecord(
                id: id, kind: old.kind, confirmed: true, count: count, fileCount: files.count,
                cursor: 0, frozenAt: old.frozenAt, selection: old.selection
            )
            if document.intakeBaselineImportIDs?.contains(old.id) == true {
                result.document.intakeBaselineImportIDs?.append(id)
            }
        }

        for file in waiting {
            let lines = String(decoding: file.bytes, as: UTF8.self).split(separator: "\n").map(String.init)
            guard let notes = try? lines.map({ try JSONDecoder().decode(CalendarWaitingNote.self, from: Data($0.utf8)) }) else {
                calendarWorkerLog.error("calendar file in the queue not understood; left as it is")
                continue
            }
            var kept: [CalendarFiledLine] = []
            for (note, json) in zip(notes, lines) {
                let key = note.identity.key
                let sent = record[key].flatMap { $0.wasSent ? $0 : nil }
                // A new pairing empties the record. The note then says itself which calendar it came from.
                let recorded = sent?.holders.filter(known.contains) ?? []
                guard isOff(recorded.isEmpty ? document.calendars.filter(note.names).map(\.key) : recorded) else {
                    kept.append(CalendarFiledLine(identity: note.identity, json: json, window: file.window))
                    continue
                }
                guard var entry = result.upserts[key] ?? sent else { continue }
                if note.change == .added {
                    // The note says the event is new to the journal, so switched on again it is.
                    let holders = entry.holders
                    entry = CalendarSentEntry(identity: note.identity)
                    entry.holders = holders
                } else if entry.wasSent {
                    // The journal has an older version. Switched on again, the event goes as changed.
                    entry.fingerprint = nil
                    entry.placementFree = nil
                    entry.removed = false
                }
                result.upserts[key] = entry
            }
            guard kept.count < notes.count else { continue }
            result.cancelled.append(file.itemID)
            if !kept.isEmpty {
                result.files.append(CalendarPendingFile(file: CalendarNoteFiles.file(kept), timeZoneIdentifier: file.timeZoneIdentifier))
            }
        }
        return result
    }

    // MARK: routine checks

    /// One routine check, from the back edge to one year ahead. Edits to events that ended
    /// before the back edge are not followed.
    func routineCheck(
        document input: CalendarSourceDocument,
        record: [String: CalendarSentEntry],
        now: Date,
        timeZone: TimeZone
    ) throws -> CalendarCheckOutcome? {
        guard let spanStartSeconds = input.spanStart else { return nil }
        let noticed = CalendarWire.wholeSeconds(now)
        var document = input
        try self.reconcileCalendars(&document)
        let importing = Self.importingKeys(document)
        let readSet = document.calendars.filter { $0.followed && $0.present && !importing.contains($0.key) }
        let readKeys = Set(readSet.map(\.key))
        let liveKeys = Set(document.calendars.filter(\.present).map(\.key))

        let spanStart = Date(timeIntervalSince1970: TimeInterval(spanStartSeconds))
        var backEdge = CalendarWire.adding(days: -self.settings.lookBackDays, to: now, in: timeZone)
        if let last = document.lastCompletedCheck {
            backEdge = min(backEdge, Date(timeIntervalSince1970: TimeInterval(last - 86_400)))
        }
        backEdge = max(backEdge, spanStart)
        let end = Self.readEnd(now: now, timeZone: timeZone)
        let events = try self.read(readSet, from: backEdge, to: end, birthdayFloor: Self.birthdayFloor(document, timeZone: timeZone))
        let sightings = self.gather(events, calendars: document.calendars, timeZone: timeZone)

        var upserts: [String: CalendarSentEntry] = [:]
        var filed: [CalendarFiledLine] = []
        var recent: [CalendarRecentNote] = []
        for identityKey in sightings.keys.sorted(by: CalendarWire.precedes) {
            let sighting = sightings[identityKey]!
            let old = record[identityKey]
            guard let content = try self.content(of: sighting.winner, identity: sighting.identity, timeZone: timeZone) else {
                continue
            }
            let fingerprint = content.fingerprint
            var entry = old ?? CalendarSentEntry(identity: sighting.identity)
            entry.holders = Self.holders(old?.holders ?? [], seen: sighting.holderKeys, readKeys: readKeys, liveKeys: liveKeys)
            entry.firstMissingAt = nil
            // The last winner was read: a new calendar name is a rename or a real move between
            // followed calendars. Not read (switched off, coming in, unreadable): the name alone
            // is never a change.
            let lastWinnerRead = old?.winner.map(readKeys.contains) ?? false
            let renamed = lastWinnerRead && old?.calendar != content.calendar
            let change: CalendarNoteChange?
            if old?.skipped == fingerprint, !renamed {
                change = nil
            } else if let old, old.wasSent, !old.removed {
                change = old.fingerprint == fingerprint && !renamed ? nil : .changed
            } else {
                change = .added
            }
            guard let change else {
                // A last winner that was not read hands over to this read's winner, so an edit
                // is never held back waiting on a calendar that is off or still coming in. The
                // calendar name last sent stands.
                if let old, old.wasSent, let winner = old.winner, !readKeys.contains(winner) {
                    entry.winner = sighting.winner.calendar.key
                }
                if entry != old {
                    upserts[identityKey] = entry
                }
                continue
            }
            let changedAt = CalendarSourceEngine.changedAt(
                lastModified: sighting.winner.event.lastModified,
                created: sighting.winner.event.created,
                previous: old?.changedAt,
                now: now,
                lastNoticed: document.lastNoticed
            )
            let line = CalendarNoteLine(change: change, changedAt: CalendarWireInstant(seconds: changedAt, timeZone: timeZone), content: content)
            if let problem = CalendarNoteValidator.problem(with: line) {
                calendarWorkerLog.error("calendar note skipped: \(String(describing: problem), privacy: .public)")
                entry.skipped = fingerprint
                upserts[identityKey] = entry
                continue
            }
            let kind: CalendarRecentKind = change == .added ? .added : Self.changeKind(old: old, content: content)
            Self.recordSent(&entry, line: line, winner: sighting.winner)
            upserts[identityKey] = entry
            if let json = line.json, let window = line.changedAt.window {
                filed.append(CalendarFiledLine(identity: sighting.identity, json: json, window: window))
                recent.append(CalendarRecentNote(kind: kind, title: content.title, changedAt: changedAt))
            }
        }

        // An identity is removed only when a read covering its last start misses it, every
        // calendar that last held it is followed and readable, and an earlier check at least
        // `removalConfirmationSeconds` before missed it too.
        let readFrom = CalendarWire.wholeSeconds(backEdge)
        let readTo = CalendarWire.wholeSeconds(end)
        for (identityKey, old) in record where sightings[identityKey] == nil && old.wasSent && !old.removed {
            guard let startAt = old.startAt, startAt >= readFrom, startAt < readTo,
                  !old.holders.isEmpty, old.holders.allSatisfy(readKeys.contains)
            else {
                continue
            }
            guard let firstMissing = old.firstMissingAt else {
                var entry = old
                entry.firstMissingAt = noticed
                upserts[identityKey] = entry
                continue
            }
            guard noticed - firstMissing >= self.settings.removalConfirmationSeconds else { continue }
            let changedAt = CalendarSourceEngine.changedAt(lastModified: nil, created: nil, previous: old.changedAt, now: now, lastNoticed: document.lastNoticed)
            let line = CalendarNoteLine(
                change: .removed,
                changedAt: CalendarWireInstant(seconds: changedAt, timeZone: timeZone),
                content: .removed(identity: old.identity, title: old.title, calendar: old.calendar, account: old.account)
            )
            guard CalendarNoteValidator.problem(with: line) == nil, let json = line.json, let window = line.changedAt.window else {
                continue
            }
            var entry = old
            entry.removed = true
            entry.changedAt = changedAt
            entry.firstMissingAt = nil
            upserts[identityKey] = entry
            filed.append(CalendarFiledLine(identity: old.identity, json: json, window: window))
            recent.append(CalendarRecentNote(kind: .removed, title: old.title, changedAt: changedAt))
        }

        document.lastCompletedCheck = noticed
        document.lastNoticed = max(document.lastNoticed ?? noticed, noticed)
        document.noteRecent(recent)
        let files = CalendarNoteFiles.files(from: filed).map {
            CalendarPendingFile(file: $0, timeZoneIdentifier: timeZone.identifier)
        }
        return CalendarCheckOutcome(document: document, upserts: upserts, files: files, noteCount: filed.count)
    }

    // MARK: frozen sets

    func removeFrozen(id: String) {
        self.frozenCache.removeValue(forKey: id)
        try? FileManager.default.removeItem(at: self.frozenURL(id: id))
    }

    /// Frozen sets no import points to any more.
    func removeFrozen(except referenced: Set<String>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: self.importsURL.path) else { return }
        for name in names where name.hasSuffix(".json") {
            let id = String(name.dropLast(5))
            if !referenced.contains(id) {
                self.removeFrozen(id: id)
            }
        }
    }

    func frozenIdentityKeys(importID: String) throws -> Set<String> {
        guard let frozen = try self.frozen(id: importID) else { return [] }
        var keys = Set<String>()
        for file in frozen.files {
            for line in file.lines {
                keys.insert(line.line.identity.key)
            }
        }
        return keys
    }

    /// `nil` when the set is gone, or damaged so it can never be read. Throws when it is there and
    /// can't be read just now, so nobody takes it for empty.
    private func frozen(id: String) throws -> CalendarFrozenImport? {
        if let cached = self.frozenCache[id] { return cached }
        let data: Data
        do {
            data = try Data(contentsOf: self.frozenURL(id: id))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            calendarWorkerLog.error("calendar import set not readable now: \(String(describing: type(of: error)), privacy: .public)")
            throw error
        }
        do {
            let frozen = try JSONDecoder().decode(CalendarFrozenImport.self, from: data)
            self.frozenCache[id] = frozen
            return frozen
        } catch {
            calendarWorkerLog.error("calendar import set damaged: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }

    private func writeFrozen(_ frozen: CalendarFrozenImport, id: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(frozen)
        try FileManager.default.createDirectory(at: self.importsURL, withIntermediateDirectories: true)
        try data.write(to: self.frozenURL(id: id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        self.frozenCache[id] = frozen
    }

    private func frozenURL(id: String) -> URL {
        self.importsURL.appendingPathComponent("\(id).json")
    }

    // MARK: reading

    /// The end of every read: one year ahead of today.
    nonisolated static func readEnd(now: Date, timeZone: TimeZone) -> Date {
        CalendarWire.adding(years: 1, to: CalendarWire.startOfDay(now, in: timeZone), in: timeZone)
    }

    /// Birthdays start at the later of the span's start and the start of the setup year. iOS
    /// expands a contact's birthday back to 1604, and those past copies add nothing.
    nonisolated static func birthdayFloor(_ document: CalendarSourceDocument, timeZone: TimeZone) -> Date {
        let spanStart = Date(timeIntervalSince1970: TimeInterval(document.spanStart ?? 0))
        let setupYear = CalendarWire.startOfYear(
            Date(timeIntervalSince1970: TimeInterval(document.setupAt ?? 0)),
            in: timeZone
        )
        return max(spanStart, setupYear)
    }

    /// Reads events that start in `from..<to`, in consecutive pages of at most `pageYears`. An
    /// event straddling a page edge is kept only in the page it starts in.
    func read(
        _ calendars: [CalendarFollowRecord],
        from: Date,
        to: Date,
        birthdayFloor: Date
    ) throws -> [CalendarEventRecord] {
        guard !calendars.isEmpty, from < to else { return [] }
        let identifiers = calendars.map(\.identifier)
        let birthdays = Set(calendars.filter(\.isBirthdays).map(\.identifier))
        var events: [CalendarEventRecord] = []
        var pageStart = from
        while pageStart < to {
            let pageEnd = self.settings.pageYears.map {
                min(to, CalendarWire.adding(years: $0, to: pageStart, in: CalendarWire.utc))
            } ?? to
            for event in try self.reader.events(from: pageStart, to: pageEnd, calendarIDs: identifiers) {
                guard let start = event.start else {
                    calendarWorkerLog.notice("calendar event without a start skipped")
                    continue
                }
                guard start >= pageStart, start < pageEnd else { continue }
                if birthdays.contains(event.calendarID), start < birthdayFloor { continue }
                events.append(event)
            }
            pageStart = pageEnd
        }
        return events
    }

    private struct Copy {
        let calendar: CalendarFollowRecord
        let event: CalendarEventRecord
    }

    private struct Sighting {
        let identity: CalendarIdentity
        var copies: [Copy]

        /// The copy from the calendar first in order of (name, identifier).
        var winner: Copy {
            self.copies.min { CalendarSourceEngine.calendarPrecedes($0.calendar, $1.calendar) }!
        }

        var holderKeys: [String] {
            Array(Set(self.copies.map(\.calendar.key))).sorted()
        }
    }

    private func gather(_ events: [CalendarEventRecord], calendars: [CalendarFollowRecord], timeZone: TimeZone) -> [String: Sighting] {
        let byIdentifier = Dictionary(
            calendars.filter(\.present).map { ($0.identifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var sightings: [String: Sighting] = [:]
        for event in events {
            guard let calendar = byIdentifier[event.calendarID],
                  let identity = CalendarNoteBuilder.identity(of: event, deviceTimeZone: timeZone)
            else {
                continue
            }
            sightings[identity.key, default: Sighting(identity: identity, copies: [])].copies.append(Copy(calendar: calendar, event: event))
        }
        return sightings
    }

    private func content(of copy: Copy, identity: CalendarIdentity, timeZone: TimeZone) throws -> CalendarNoteContent? {
        var seriesRule: CalendarRepeatRule?
        if CalendarNoteBuilder.repeats(copy.event), copy.event.repeatRules.isEmpty {
            seriesRule = try self.reader.seriesRule(seriesID: identity.event)
        }
        guard let content = CalendarNoteBuilder.content(
            of: copy.event,
            identity: identity,
            calendarName: copy.calendar.title,
            accountName: copy.calendar.accountName,
            deviceTimeZone: timeZone,
            seriesRule: seriesRule
        ) else {
            calendarWorkerLog.notice("calendar event without a start skipped")
            return nil
        }
        return content
    }

    /// Recognises calendars by identifier and, when an account resync changes identifiers, by
    /// account and name, so a resync never stops following a calendar or resends its events.
    /// When account and name match more than one calendar, the calendar counts as new, and if
    /// any of the matching calendars was off, it comes back off. A calendar first seen after
    /// setup starts off, as at setup: the owner switches it on, and its switch-on is counted.
    @discardableResult
    private func reconcileCalendars(_ document: inout CalendarSourceDocument) throws -> [CalendarInfo] {
        let live = try self.reader.calendars()
        for index in document.calendars.indices {
            document.calendars[index].present = false
        }
        var unmatched: [CalendarInfo] = []
        for info in live {
            if let index = document.calendars.firstIndex(where: { $0.identifier == info.identifier }) {
                document.calendars[index].present = true
                document.calendars[index].title = info.title
                document.calendars[index].accountName = info.accountName
                document.calendars[index].isBirthdays = info.isBirthdays
            } else {
                unmatched.append(info)
            }
        }
        for info in unmatched {
            let sameName = unmatched.filter { $0.accountName == info.accountName && $0.title == info.title }
            let candidates = document.calendars.indices.filter { index in
                let known = document.calendars[index]
                return !known.present && known.accountName == info.accountName && known.title == info.title
            }
            if candidates.count == 1, sameName.count == 1 {
                let index = candidates[0]
                document.calendars[index].identifier = info.identifier
                document.calendars[index].present = true
                document.calendars[index].isBirthdays = info.isBirthdays
                continue
            }
            // Resynced calendars that were all on stay on; anything else starts off.
            let anyOff = candidates.isEmpty || candidates.contains { !document.calendars[$0].followed }
            document.calendars.append(CalendarFollowRecord(
                key: UUID().uuidString,
                identifier: info.identifier,
                accountName: info.accountName,
                title: info.title,
                isBirthdays: info.isBirthdays,
                followed: !anyOff,
                present: true
            ))
        }
        return live
    }

    // MARK: building

    private static func frozenLine(_ line: CalendarNoteLine, entry: CalendarSentEntry, baseline: Int64?, kind: CalendarRecentKind) -> CalendarFrozenLine {
        CalendarFrozenLine(
            line: CalendarFiledLine(identity: line.content.identity, json: line.json ?? "", window: line.changedAt.window!),
            change: line.change,
            entry: entry,
            baseline: baseline,
            recent: CalendarRecentNote(kind: kind, title: line.content.title, changedAt: line.changedAt.seconds)
        )
    }

    private static func freeze(
        _ lines: [CalendarFrozenLine],
        sightings: [String: [String]],
        skips: [String: CalendarSentEntry]
    ) -> CalendarFrozenImport {
        let byKey = Dictionary(lines.map { ($0.line.identity.key, $0) }, uniquingKeysWith: { first, _ in first })
        let files = CalendarNoteFiles.files(from: lines.map(\.line)).map { file in
            CalendarFrozenFile(lines: file.identityKeys.compactMap { byKey[$0] })
        }
        return CalendarFrozenImport(files: files, sightings: sightings, skips: skips)
    }

    private static func recordSent(_ entry: inout CalendarSentEntry, line: CalendarNoteLine, winner: Copy) {
        entry.fingerprint = line.content.fingerprint
        entry.placementFree = line.content.placementFreeFingerprint
        entry.changedAt = line.changedAt.seconds
        entry.start = line.content.start
        entry.end = line.content.end
        entry.startAt = winner.event.start.map(CalendarWire.wholeSeconds)
        entry.title = line.content.title
        entry.calendar = line.content.calendar
        entry.account = line.content.account
        entry.winner = winner.calendar.key
        entry.removed = false
        entry.firstMissingAt = nil
        entry.skipped = nil
    }

    /// Moved when only `start` and `end` changed; changed otherwise.
    private static func changeKind(old: CalendarSentEntry?, content: CalendarNoteContent) -> CalendarRecentKind {
        guard let old, let placementFree = old.placementFree else { return .changed }
        return placementFree == content.placementFreeFingerprint ? .moved : .changed
    }

    /// Calendars that were read are replaced by what the read saw; calendars not read keep
    /// their place; calendars no longer on the device go once the identity is seen elsewhere.
    private static func holders(_ old: [String], seen: [String], readKeys: Set<String>, liveKeys: Set<String>) -> [String] {
        let kept = old.filter { liveKeys.contains($0) && !readKeys.contains($0) }
        return Array(Set(kept).union(seen)).sorted()
    }

    private static func holders(_ old: [String], adding keys: [String], liveKeys: Set<String>) -> [String] {
        Array(Set(old.filter(liveKeys.contains)).union(keys)).sorted()
    }

    nonisolated static func importingKeys(_ document: CalendarSourceDocument) -> Set<String> {
        Set(document.imports.compactMap { record in
            if case .calendar(let key) = record.kind { return key }
            return nil
        })
    }
}
