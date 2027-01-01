// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

/// Which journal last took something in from this device. Status says "all caught up" only for that one.
/// What came from a watch is kept a second time by itself, for the watch's page.
///
/// It names one journal, so taking something in from here makes any earlier one read as "nothing yet".
/// So does a launch that can't read it, and a write that didn't last: the next delivery puts it right.
/// Note one only once its delivery is settled. Nothing waits on this, and it can't fail a delivery.
@MainActor
@Observable
final class JournalDeliveryRecord {
    private static let key = "solstone.journalDelivery.v1"
    private static let watchKey = "solstone.journalDelivery.watch.v1"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let currentJournal: @MainActor () -> String
    /// What this launch noted. Until then the stored value is read each time, as a launch before the device
    /// is first unlocked can't see it yet.
    private var noted: String?
    private var notedFromWatch: String?

    init(defaults: UserDefaults = .standard, currentJournal: @escaping @MainActor () -> String) {
        self.defaults = defaults
        self.currentJournal = currentJournal
    }

    /// The paired journal, or `nil` without one.
    var pairedJournal: String? {
        let journal = self.currentJournal()
        return journal.isEmpty ? nil : journal
    }

    /// Whether the paired journal is known to have taken something in from this device.
    var pairedJournalHasTakenIn: Bool {
        guard let journal = self.pairedJournal else { return false }
        return journal == (self.noted ?? self.defaults.string(forKey: Self.key))
    }

    /// Whether any of it came from a watch.
    var pairedJournalHasTakenInFromWatch: Bool {
        guard let journal = self.pairedJournal else { return false }
        return journal == (self.notedFromWatch ?? self.defaults.string(forKey: Self.watchKey))
    }

    func note(_ journal: String, fromWatch: Bool = false) {
        guard !journal.isEmpty else { return }
        if self.noted != journal {
            self.defaults.set(journal, forKey: Self.key)
            self.noted = journal
        }
        if fromWatch, self.notedFromWatch != journal {
            self.defaults.set(journal, forKey: Self.watchKey)
            self.notedFromWatch = journal
        }
    }

    /// For an answer that doesn't name its journal: `journal` is the one paired when the item was sent, and
    /// another one paired since may be the one that answered.
    func note(sentTo journal: String?) {
        guard let journal, journal == self.pairedJournal else { return }
        self.note(journal)
    }
}

extension ShareImportStore {
    /// An import the paired journal accepted before this was kept counts. Nothing else on this device says which
    /// journal took it.
    func noteAcceptedImports(in record: JournalDeliveryRecord) {
        guard let journal = record.pairedJournal, !record.pairedJournalHasTakenIn,
              (try? self.loadLedger())?.values.contains(where: { $0.instanceID == journal }) == true
        else { return }
        record.note(journal)
    }
}
