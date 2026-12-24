// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// The app's half of the optional handshake with the journal page, one per web view.
///
/// The app tells the page whether it is being shown and whether the journal is within reach. The
/// page says when it has checked its own lock and has something to show. A page that never says
/// it is ready runs on its own, exactly as before. Nothing here grants access to anything.
@MainActor
final class JournalContinuity {
    enum Visibility: String, CaseIterable, Sendable { case preparing, visible, hidden, retired }
    enum Availability: String, CaseIterable, Sendable { case unknown, available, unavailable }
    enum Settled: String, CaseIterable, Sendable { case content, empty, error, locked, unverified }
    enum WakeReason: String, CaseIterable, Sendable { case blocked, refused }
    struct WakeAnswer: Equatable, Sendable { var accepted: Bool; var restored: Bool }

    nonisolated static let version = 1
    nonisolated static let ready = "continuity.ready"
    nonisolated static let settled = "continuity.settled"
    nonisolated static let wake = "continuity.wake"
    nonisolated static let types = [ready, settled, wake]
    nonisolated static let event = "solstone-journal-continuity"

    let session: String
    /// Rises with every state the page is told. A `settled` names the one it answers.
    private(set) var sequence = 1
    private(set) var visibility: Visibility
    private(set) var availability: Availability
    /// The document that has said it takes part. Nil until one does.
    private(set) var documentID: String?
    private var pageSequence = 0
    /// False from the start of a navigation until it is known which document is on screen.
    private(set) var isDocumentKnown = false
    private(set) var navigation = 0

    /// Runs after the state changes, to tell the page and any document loaded later.
    var onChange: @MainActor () -> Void = {}
    /// Runs when only a document loaded later is to hear of it.
    var onNextDocument: @MainActor () -> Void = {}
    var onReady: @MainActor () -> Void = {}
    var onSettled: @MainActor (Settled, _ answers: Int) -> Void = { _, _ in }
    var onWake: @MainActor (WakeReason) async -> WakeAnswer = { _ in WakeAnswer(accepted: false, restored: false) }

    init(
        visibility: Visibility = .visible,
        availability: Availability = .unknown,
        session: String = UUID().uuidString.lowercased()
    ) {
        self.session = session
        self.visibility = visibility
        self.availability = availability
    }

    var state: [String: Any] {
        [
            "version": Self.version,
            "session": self.session,
            "sequence": self.sequence,
            "visibility": self.visibility.rawValue,
            "availability": self.availability.rawValue,
        ]
    }

    /// Tells the page it is now shown, hidden or prepared. Returns the sequence to wait for.
    /// Being shown is always news, since each time the page has to check itself again. A retired
    /// page stays retired.
    @discardableResult
    func show(as visibility: Visibility) -> Int {
        guard self.visibility != .retired, visibility != self.visibility || visibility == .visible else { return self.sequence }
        self.visibility = visibility
        self.changed()
        return self.sequence
    }

    /// The page now loaded is about to be replaced. Whatever takes its place starts out shown,
    /// and this one isn't told.
    func startNextDocument(as visibility: Visibility) {
        guard self.visibility != .retired else { return }
        self.visibility = visibility
        self.sequence += 1
        self.onNextDocument()
    }

    func note(availability: Availability) {
        guard self.visibility != .retired, availability != self.availability else { return }
        self.availability = availability
        self.changed()
    }

    /// The page's document is going away. Nothing it still says counts.
    func documentEnded() {
        self.documentID = nil
        self.pageSequence = 0
        self.isDocumentKnown = false
    }

    func navigationStarted() {
        self.navigation += 1
        self.isDocumentKnown = false
    }

    /// The navigation is over. A cancelled one leaves the document that was there. Ignored if
    /// another has started since.
    func navigationEnded(_ navigation: Int, on document: String?) {
        guard navigation == self.navigation else { return }
        self.isDocumentKnown = document != nil && document == self.documentID
    }

    /// The page on screen takes part, so it can be told to stop and asked to check itself.
    var isTakingPart: Bool { self.documentID != nil && self.isDocumentKnown && self.visibility != .retired }

    private func changed() {
        self.sequence += 1
        self.onChange()
    }

    /// The reply for a message from the document now on screen, or nil to ignore it whole. The
    /// caller has checked that it comes from the journal's own top document.
    func receive(_ message: [String: Any], from document: String) async -> [String: Any]? {
        guard self.visibility != .retired,
              let id = message["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
              Self.integer(message["version"]) == Self.version,
              message["session"] as? String == self.session,
              let sequence = Self.integer(message["sequence"]), sequence > 0,
              let type = message["type"] as? String
        else { return nil }

        if type == Self.ready {
            if self.documentID == document {
                guard sequence > self.pageSequence else { return nil }
            }
            self.documentID = document
            self.pageSequence = sequence
            self.isDocumentKnown = true
            self.onReady()
            return self.state
        }
        guard self.documentID == document, sequence > self.pageSequence else { return nil }
        switch type {
        case Self.settled:
            guard let state = (message["state"] as? String).flatMap(Settled.init(rawValue:)),
                  let answers = Self.integer(message["answers"]), answers > 0, answers <= self.sequence
            else { return nil }
            self.pageSequence = sequence
            self.onSettled(state, answers)
            return [:]
        case Self.wake:
            guard let reason = (message["reason"] as? String).flatMap(WakeReason.init(rawValue:)) else { return nil }
            self.pageSequence = sequence
            // A page the owner can't see has nothing to wake the journal for.
            guard self.visibility == .visible else { return ["accepted": false, "restored": false] }
            let answer = await self.onWake(reason)
            return ["accepted": answer.accepted, "restored": answer.restored]
        default:
            return nil
        }
    }

    /// A whole number, and not a boolean, which bridges to `NSNumber` too.
    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let whole = Int(exactly: number.doubleValue) else { return nil }
        return whole
    }
}
