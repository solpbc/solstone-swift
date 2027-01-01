// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
@testable import solstone_swift
import XCTest

/// A record with its own storage, for a journal the test can change.
@MainActor
final class JournalDeliveryFixture {
    var paired: String
    let defaults: UserDefaults
    private(set) var record: JournalDeliveryRecord

    init(paired: String = "journal-a", _ test: XCTestCase) {
        self.paired = paired
        let suite = "journal-delivery-\(UUID().uuidString)"
        self.defaults = UserDefaults(suiteName: suite)!
        self.record = JournalDeliveryRecord(defaults: self.defaults) { "" }
        test.addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        self.reopen()
    }

    var hasTakenIn: Bool { self.record.pairedJournalHasTakenIn }
    var hasTakenInFromWatch: Bool { self.record.pairedJournalHasTakenInFromWatch }

    /// Start the app again on what was stored.
    func reopen() {
        self.record = JournalDeliveryRecord(defaults: self.defaults) { [weak self] in self?.paired ?? "" }
    }
}

@MainActor
final class JournalDeliveryRecordTests: XCTestCase {
    func testTheRecordIsForOneJournalAndOutlivesTheApp() {
        let journal = JournalDeliveryFixture(self)
        XCTAssertFalse(journal.hasTakenIn, "unknown reads as nothing yet")
        journal.record.note("journal-a")
        XCTAssertTrue(journal.hasTakenIn)
        journal.reopen()
        XCTAssertTrue(journal.hasTakenIn)

        journal.paired = "journal-b"
        XCTAssertFalse(journal.hasTakenIn, "what another journal took in says nothing of this one")
        journal.paired = ""
        XCTAssertFalse(journal.hasTakenIn)
        journal.record.note("")
        XCTAssertFalse(journal.hasTakenIn)

        journal.paired = "journal-b"
        journal.record.note("journal-b")
        XCTAssertTrue(journal.hasTakenIn)
        journal.paired = "journal-a"
        XCTAssertFalse(journal.hasTakenIn, "coming back waits for the next delivery")
        journal.record.note("journal-a")
        journal.reopen()
        XCTAssertTrue(journal.hasTakenIn)
    }

    func testWhatCameFromAWatchIsKeptByItself() {
        let journal = JournalDeliveryFixture(self)
        journal.record.note("journal-a")
        XCTAssertTrue(journal.hasTakenIn)
        XCTAssertFalse(journal.hasTakenInFromWatch, "only this device's own things went in")
        journal.record.note("journal-a", fromWatch: true)
        XCTAssertTrue(journal.hasTakenInFromWatch)
        journal.reopen()
        XCTAssertTrue(journal.hasTakenInFromWatch)

        journal.paired = "journal-b"
        XCTAssertFalse(journal.hasTakenInFromWatch)
        journal.record.note("journal-b")
        XCTAssertTrue(journal.hasTakenIn)
        XCTAssertFalse(journal.hasTakenInFromWatch, "the watch's things went to another journal")
        journal.record.note("journal-b", fromWatch: true)
        XCTAssertTrue(journal.hasTakenInFromWatch)
        journal.paired = ""
        XCTAssertFalse(journal.hasTakenInFromWatch)
    }

    func testAnAnswerFromAnEarlierJournalIsNotCountedForTheOnePairedNow() {
        let journal = JournalDeliveryFixture(self)
        let sentTo = journal.record.pairedJournal
        journal.paired = "journal-b"
        journal.record.note(sentTo: sentTo)
        journal.record.note(sentTo: nil)
        XCTAssertFalse(journal.hasTakenIn)
        journal.paired = "journal-a"
        XCTAssertFalse(journal.hasTakenIn)
        journal.record.note(sentTo: sentTo)
        XCTAssertTrue(journal.hasTakenIn)
    }

    func testAnEarlierImportCountsOnlyForTheJournalItNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("earlier-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShareImportStore(cacheRootURL: root)
        func accept(by instanceID: String?) throws {
            try store.recordDelivered(
                itemID: UUID().uuidString.lowercased(), basis: "created", contentType: "text/plain", targetJournal: "imports",
                serverPath: nil, serverTimestamp: nil, filename: nil, originApp: nil, itemTime: nil, instanceID: instanceID
            )
        }

        let journal = JournalDeliveryFixture(self)
        store.noteAcceptedImports(in: journal.record)
        XCTAssertFalse(journal.hasTakenIn)
        try accept(by: nil)
        try accept(by: "journal-b")
        store.noteAcceptedImports(in: journal.record)
        XCTAssertFalse(journal.hasTakenIn)
        try accept(by: "journal-a")
        store.noteAcceptedImports(in: journal.record)
        XCTAssertTrue(journal.hasTakenIn)
        XCTAssertFalse(journal.hasTakenInFromWatch, "an import didn't come from a watch")
    }
}
