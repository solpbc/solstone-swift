// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneMobile

/// What a Garmin watch is owed about its glows. One answer covers all it has sent since the last.
/// `GarminWatchManager` has the link, and sends one thing at a time over it.
@MainActor
final class GarminGlowCourier {
    /// The watch sends its items in bursts of eight.
    private static let mostItems = 8
    private static let wordsInAPiece = 20

    private struct Owed {
        var items: [(id: String, message: Data)] = []
        var offer = false
        var piece: Int?
        var isWanted = false
    }

    let spool: GarminGlowSpool
    private let offer: @MainActor () async -> GarminGlowOffer?
    private var owed = Owed()

    init(spool: GarminGlowSpool, offer: @escaping @MainActor () async -> GarminGlowOffer?) {
        self.spool = spool
        self.offer = offer
    }

    /// The watch waits for an answer.
    var isDue: Bool { self.owed.isWanted }

    func owe(_ heard: GarminGlowInbox.Heard, _ message: Data) {
        switch heard.kind {
        case .hello:
            self.owed.offer = true
        case .words:
            self.owed.piece = heard.part
        case .voice, .note, .end:
            self.owed.items.removeAll { $0.id == heard.item }
            self.owed.items.append((heard.item, message.prefix(GarminGlowInbox.headerLength)))
            if self.owed.items.count > Self.mostItems { self.owed.items.removeFirst() }
        }
        self.owed.isWanted = self.owed.isWanted || heard.reply
    }

    /// Nothing can be sent. The watch asks again.
    func release() {
        self.owed = Owed()
    }

    /// The answer to all that is owed. That is taken out first, so what comes meanwhile gets the next one.
    func takeAnswer() async -> [String: Any] {
        let owed = self.owed
        self.owed = Owed()
        var answer: [String: Any] = ["v": 1]
        if !owed.items.isEmpty {
            answer["g"] = await self.spool.standings(of: owed.items.map(\.message))
                .map { [$0.item, $0.next, $0.done ? 1 : 0] as [Any] }
        }
        guard let offer = await self.offer() else { return answer }
        let revision = offer.words?.rev ?? ""
        if owed.offer || !owed.items.isEmpty {
            answer["c"] = [offer.glow ? 1 : 0, offer.voice ? 1 : 0, offer.scene, offer.mark, revision] as [Any]
        }
        if let piece = owed.piece, let words = offer.words?.words {
            let wanted = words.dropFirst(piece * Self.wordsInAPiece).prefix(Self.wordsInAPiece)
            answer["w"] = [
                revision, piece, (words.count + Self.wordsInAPiece - 1) / Self.wordsInAPiece,
                wanted.map { [$0.display, $0.kind.rawValue] },
            ] as [Any]
        }
        return answer
    }
}
