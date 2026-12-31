// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
@testable import solstone_swift
import XCTest

/// Where a phone starts when it has no memory of the watch, or an old one. Every slab meets a new spool,
/// so each of these also holds across restarts.
final class GarminSpoolStartTests: XCTestCase {
    private actor Journal {
        var sent: [GarminCommittedSegment] = []
        func record(_ segment: GarminCommittedSegment) -> GarminCommitOutcome {
            self.sent.append(segment)
            return .committed
        }
        func clear() { self.sent = [] }
    }

    private typealias Slv3 = GarminSlv3Protocol
    private static let epoch: Int64 = 1_797_200_000
    private let (start, end, ask) = (Slv3.flagSegStart, Slv3.flagSegEnd, Slv3.flagAckReq)
    private let (mark, back) = (Slv3.flagMorePending, Slv3.flagBgOrigin)
    private let journal = Journal()
    private var root: URL!
    private var restOf: @Sendable (Data) -> GarminSlabSpool.Rest? = {
        GarminSlabSpool.Rest(skippedMs: 120_700, lengthMs: 3_400, leftOut: false, audio: Data("rest:".utf8) + $0)
    }

    override func setUpWithError() throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("garmin-start-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.root)
    }

    private func slab(
        _ seq: Int, _ flags: UInt8 = 0, clip: Int = 1, made: Int = Slv3.madeWithOthersWaiting, text: String? = nil
    ) -> Data {
        Slv3.encodeSlv3(
            flags: flags, segId: clip, seq: Int64(seq), segEpochSec: Self.epoch + Int64(clip) * 300,
            tzOffsetMin: -420, relMs: Int64(seq) * 1_000, payload: Data((text ?? "<\(seq)>").utf8), madeWith: made
        )
    }

    private func old(_ seq: Int, _ flags: UInt8 = 0, clip: Int = 1) -> Data {
        self.slab(seq, flags, clip: clip, made: Slv3.madeBeforeMarks)
    }

    private func send(_ raw: Data) async -> GarminSlabSpool.SlabAction {
        let journal = self.journal
        return await GarminSlabSpool(rootURL: self.root, restOf: self.restOf) { await journal.record($0) }
            .onSlab(deviceKey: "dev", rawSlab: raw)
    }

    private func acks(_ slabs: Data...) async -> [Int64] { await self.acks(slabs) }
    private func acks(_ slabs: [Data]) async -> [Int64] {
        var answers: [Int64] = []
        for raw in slabs { answers.append(await self.send(raw).ackSeq) }
        return answers
    }

    private func sounds() async -> [String] { await self.journal.sent.map { String(decoding: $0.audioData, as: UTF8.self) } }
    private func numbers(_ range: ClosedRange<Int>) -> String { range.map { "<\($0)>" }.joined() }

    private func files() -> [URL] {
        FileManager.default.enumerator(at: self.root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
    }

    private func held() -> [Int] {
        self.files().map(\.lastPathComponent).filter { $0.hasPrefix("slab_") }.compactMap { Int($0.dropFirst(5).prefix(10)) }.sorted()
    }

    private func startOver() async throws {
        if FileManager.default.fileExists(atPath: self.root.path) { try FileManager.default.removeItem(at: self.root) }
        await self.journal.clear()
    }

    /// One Ogg page of short packets.
    private static func page(_ number: Int, at position: Int, _ packets: [Data]) -> Data {
        func little(_ value: Int, _ size: Int) -> [UInt8] { (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        var out: [UInt8] = Array("OggS".utf8) + [0, number == 0 ? 2 : 0]
        out += little(position, 8) + little(9, 4) + little(number, 4) + little(0, 4)
        out += [UInt8(packets.count)] + packets.map { UInt8($0.count) } + packets.flatMap { Array($0) }
        let check = out.reduce(UInt32(0)) { sum, byte in
            (0..<8).reduce(sum ^ UInt32(byte) << 24) { rest, _ in rest & 0x8000_0000 == 0 ? rest << 1 : rest << 1 ^ 0x04C1_1DB7 }
        }
        out.replaceSubrange(22..<26, with: little(Int(check), 4))
        return Data(out)
    }

    func testAPhoneWithNoMemoryStartsAtTheMark() async throws {
        for from in [0, self.back] {
            try await self.startOver()
            let first = await self.send(self.slab(50, self.mark | from))
            XCTAssertEqual(first.ackSeq, 50)
            // In the open app only the slab that asks gets an answer. One from the background always does.
            XCTAssertEqual(first.shouldAck, from != 0)
            let last = await self.send(self.slab(51, self.end | self.ask | from))
            XCTAssertEqual(last.ackSeq, 51)
            XCTAssertTrue(last.shouldAck)
            let next = await self.acks(self.slab(52, self.start | self.end | self.mark | from, clip: 2))
            XCTAssertEqual(next, [52])
            let sent = await self.journal.sent
            let sounds = await self.sounds()
            XCTAssertEqual(sounds, ["rest:<50><51>", "<52>"])
            // The rest begins 120.7 s into its clip and has a name of its own.
            XCTAssertEqual(sent.map(\.startedAt.timeIntervalSince1970), [Double(Self.epoch + 420), Double(Self.epoch + 600)])
            XCTAssertEqual(sent[0].durationSeconds, 3)
            XCTAssertTrue(sent[0].isPartial)
            XCTAssertEqual(sent[0].itemID, Slv3.deterministicSegmentID(deviceKey: "dev", segEpochSec: Self.epoch + 420, segId: 1))
            XCTAssertEqual(self.held(), [])
        }
    }

    func testAWatchThatSaysIsNeverGuessedAt() async throws {
        for from in [0, self.back] {
            try await self.startOver()
            // 9, the end of clip 1, is missing. Clip 2 begins at 10, and the watch goes round and round.
            let round = [
                self.slab(10, self.start | from, clip: 2), self.slab(11, self.end | from, clip: 2),
                self.slab(12, self.start | self.end | self.ask | from, clip: 3),
            ]
            for _ in 0..<3 {
                for raw in round {
                    let answer = await self.send(raw)
                    XCTAssertEqual(answer.ackSeq, -1)
                    XCTAssertFalse(answer.shouldAck)
                    XCTAssertNil(answer.rejectedReason)
                }
                let waiting = await self.send(round[2])
                XCTAssertTrue(waiting.heldWithoutStart)
            }
            XCTAssertEqual(self.held(), [10, 11, 12])
            var sounds = await self.sounds()
            XCTAssertEqual(sounds, [])
            // It was only late.
            let answers = await self.acks(self.slab(8, self.start | self.mark | from), self.slab(9, self.end | from))
            XCTAssertEqual(answers, [8, 12])
            sounds = await self.sounds()
            XCTAssertEqual(sounds, ["<8><9>", "<10><11>", "<12>"])
        }
    }

    func testAnOlderWatchHasToComeRound() async throws {
        // Joins at 3, where a clip starts. 3 again is only one failed send.
        let whole = [self.old(0, self.start), self.old(1), self.old(2, self.end)]
        let next = [self.old(3, self.start, clip: 2), self.old(4, clip: 2), self.old(5, self.end | self.ask, clip: 2)]
        var answers = await self.acks([next[0]] + next)
        XCTAssertEqual(answers, [-1, -1, -1, -1])
        answers = await self.acks(whole)
        XCTAssertEqual(answers, [0, 1, 5])
        var sounds = await self.sounds()
        XCTAssertEqual(sounds, [self.numbers(0...2), self.numbers(3...5)])
        // The same three with nothing before them: the watch goes back to 3, and the phone has all of them.
        try await self.startOver()
        answers = await self.acks(next + next)
        XCTAssertEqual(answers, [-1, -1, -1, 5, 5, 5])
        sounds = await self.sounds()
        XCTAssertEqual(sounds, [self.numbers(3...5)])
        // In the middle of a clip even that isn't enough.
        try await self.startOver()
        answers = await self.acks([self.old(8), self.old(9, self.end | self.ask), self.old(8), self.old(9, self.end | self.ask), self.old(8)])
        XCTAssertEqual(answers, [-1, -1, -1, -1, -1])
        XCTAssertEqual(self.held(), [8, 9])
    }

    func testAShortRecordingOnItsOwnIsAnswered() async throws {
        let alone = self.start | self.end | self.ask
        // It was made with nothing waiting.
        var answers = await self.acks(self.slab(40, alone, made: Slv3.madeWithNothingWaiting))
        XCTAssertEqual(answers, [40])
        // For a phone that was away, too. One that was made behind another says nothing about that other one.
        answers = await self.acks(self.slab(60, alone, clip: 2, made: Slv3.madeWithNothingWaiting), self.slab(80, alone, clip: 3))
        XCTAssertEqual(answers, [60, 60])
        let sounds = await self.sounds()
        XCTAssertEqual(sounds, ["<40>", "<60>"])
        try await self.startOver()
        answers = await self.acks(self.slab(80, alone, clip: 3), self.slab(80, alone, clip: 3))
        XCTAssertEqual(answers, [-1, -1])
        for flags in [alone, self.start | self.back] {
            try await self.startOver()
            answers = await self.acks(self.old(80, flags), self.old(80, flags))
            XCTAssertEqual(answers, [-1, 80])
        }
    }

    func testAPhoneThatWasAwayMovesOnAndKeepsWhatItHas() async throws {
        let before = (0...10).map { self.slab($0, $0 == 0 ? self.start : 0) } + [self.slab(12), self.slab(13)]
        var answers = await self.acks(before)
        XCTAssertEqual(answers.suffix(3), [10, 10, 10])
        // The same clip goes on, with a hole in it.
        answers = await self.acks(self.slab(51, self.mark), self.slab(52, self.end | self.ask))
        XCTAssertEqual(answers, [51, 52])
        var sounds = await self.sounds()
        XCTAssertEqual(sounds, [self.numbers(0...10) + "<12><13><51><52>"])
        // Another clip, past where the phone stops keeping what it needs to check a restart.
        try await self.startOver()
        answers = await self.acks([self.slab(0, self.start | self.end, clip: 0)])
        XCTAssertEqual(answers, [0])
        answers = await self.acks((1...4).map { self.slab($0, $0 == 1 ? self.start : 0) } + [
            self.slab(1_000, self.start | self.mark, clip: 9), self.slab(1_001, self.end | self.ask, clip: 9),
        ])
        XCTAssertEqual(answers.suffix(2), [1_000, 1_001])
        sounds = await self.sounds()
        XCTAssertEqual(sounds, ["<0>", self.numbers(1...4), "<1000><1001>"])
        XCTAssertEqual(self.held(), [])
    }

    func testAMarkNeverTakesANumberBack() async throws {
        let first = (0...5).map { self.slab($0, $0 == 0 ? self.start : 0) }
        _ = await self.acks(first)
        var answers = await self.acks(self.slab(3, self.mark), self.slab(6, self.mark))
        XCTAssertEqual(answers, [5, 6])
        // The watch lost its place and sends everything again. A mark doesn't cut that short.
        answers = await self.acks(first[0], self.slab(4, self.mark), first[1], first[2], first[3], first[5], self.slab(6))
        XCTAssertEqual(answers, [0, 0, 1, 2, 4, 5, 6])
        let sounds = await self.sounds()
        XCTAssertEqual(sounds, [])
    }

    func testSlabsFromBeforeTheWatchAppWasInstalledAgainAreNotTakenForNewOnes() async throws {
        for number in [0, 21, 40] {
            try await self.startOver()
            _ = await self.acks((1...40).map { self.slab($0, $0 == 1 ? self.start : 0, clip: 5) })
            XCTAssertEqual(self.held().count, 40)
            let answers = await self.acks(self.slab(number, self.start | self.mark | self.back, clip: 6, text: "new"))
            XCTAssertEqual(answers, [Int64(number)])
            let sounds = await self.sounds()
            XCTAssertEqual(sounds, [self.numbers(1...40)])
            XCTAssertEqual(self.held(), [number])
        }
        // Nor do they show that an older watch app went back to its first slab.
        try await self.startOver()
        _ = await self.acks((40...47).map { self.old($0, clip: 5) })
        let new = self.old(3, self.start, clip: 6)
        let answers = await self.acks(new, new, self.old(4, clip: 6), new)
        XCTAssertEqual(answers, [-1, -1, -1, 4])
        let sounds = await self.sounds()
        XCTAssertEqual(sounds, ["rest:" + self.numbers(40...47)])
        XCTAssertEqual(self.held(), [3, 4])
    }

    func testASlabThatCannotBeKeptMovesNothing() async throws {
        _ = await self.acks(self.slab(0, self.start))
        let state = try XCTUnwrap(self.files().first { $0.lastPathComponent.hasPrefix("state") })
        let before = try Data(contentsOf: state)
        // A file where the clip's folder belongs.
        let inTheWay = state.deletingLastPathComponent().appendingPathComponent(String(format: "seg_%010d_%05d", Self.epoch + 600, 2))
        try Data().write(to: inTheWay)
        let refused = await self.send(self.slab(50, self.mark | self.back, clip: 2))
        XCTAssertNotNil(refused.rejectedReason)
        XCTAssertFalse(refused.shouldAck)
        XCTAssertEqual(try Data(contentsOf: state), before)
        try FileManager.default.removeItem(at: inTheWay)
        let answers = await self.acks(self.slab(50, self.mark | self.back, clip: 2))
        XCTAssertEqual(answers, [50])
    }

    func testWhatCannotBePlayedIsKept() async throws {
        self.restOf = { _ in nil }
        let name = String(format: "aside_seg_%010d_%05d", Self.epoch + 300, 1)
        _ = await self.send(self.slab(50, self.mark))
        let dev = try XCTUnwrap(self.files().first { $0.lastPathComponent.hasPrefix("seg_") }).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dev.appendingPathComponent(name), withIntermediateDirectories: true)
        let answers = await self.acks(self.slab(51, self.end | self.ask), self.slab(52, self.start | self.end | self.ask, clip: 2))
        XCTAssertEqual(answers, [51, 52])
        var sounds = await self.sounds()
        XCTAssertEqual(sounds, ["<52>"])
        let kept = try FileManager.default.contentsOfDirectory(at: dev.appendingPathComponent("\(name)_2"), includingPropertiesForKeys: nil)
            .sorted { $0.path < $1.path }.map { try Data(contentsOf: $0) }
        XCTAssertEqual(kept, [self.slab(50, self.mark), self.slab(51, self.end | self.ask)])
        // Only the longest part of a rest with a hole in it is sent, so all of it is kept as well.
        try await self.startOver()
        self.restOf = { GarminSlabSpool.Rest(skippedMs: 1_000, lengthMs: 1_000, leftOut: false, audio: $0) }
        _ = await self.acks(self.slab(50, self.mark), self.slab(80, self.mark), self.slab(81, self.end | self.ask))
        sounds = await self.sounds()
        XCTAssertEqual(sounds.count, 1)
        XCTAssertEqual(self.held(), [50, 80, 81])
        // The app was killed before it could set the folder aside.
        try FileManager.default.moveItem(at: dev.appendingPathComponent(name), to: dev.appendingPathComponent(String(name.dropFirst(6))))
        _ = await self.acks(self.slab(82, self.start | self.end | self.ask, clip: 2))
        sounds = await self.sounds()
        XCTAssertEqual(sounds.count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dev.appendingPathComponent(name).path).count, 3)
        // The numbers can have no hole when the sound does.
        for leftOut in [true, false] {
            try await self.startOver()
            self.restOf = { GarminSlabSpool.Rest(skippedMs: 1_000, lengthMs: 1_000, leftOut: leftOut, audio: $0) }
            _ = await self.acks(self.slab(50, self.mark), self.slab(51, self.end | self.ask))
            XCTAssertEqual(self.held(), leftOut ? [50, 51] : [])
        }
    }

    /// Through the shared code, from slabs to what the journal gets.
    func testTheEndOfAClipReachesTheJournalWithoutItsStart() async throws {
        // The two header pages, then twelve of one second each.
        let clip = [Self.page(0, at: 0, [Data("OpusHead".utf8) + [1, 1, 0, 0, 0x80, 0x3E, 0, 0, 0, 0, 0]]), Self.page(1, at: 0, [Data("OpusTags".utf8)])]
            + (0..<12).map { n in Self.page(n + 2, at: (n + 1) * 48_000, (0..<50).map { Data([0x78, 1, UInt8(n), $0]) }) }
        let whole = clip.reduce(Data(), +)
        // Cut in the middle of the fourth page of sound, as a slab would.
        let cut = clip.prefix(5).reduce(0) { $0 + $1.count } + 40
        let rest = try XCTUnwrap(GarminSlabSpool.playableRest(Data(whole.dropFirst(cut))))
        XCTAssertEqual(rest.skippedMs, 4_000)
        XCTAssertEqual(rest.lengthMs, 8_000)
        XCTAssertEqual(rest.audio.prefix(4), Data("OggS".utf8))
        XCTAssertNil(GarminSlabSpool.playableRest(Data("no sound in here".utf8)))

        self.restOf = GarminSlabSpool.playableRest
        try await self.sendInSlabs(Data(whole.dropFirst(cut)))
        var sent = await self.journal.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].audioData, rest.audio)
        XCTAssertEqual(sent[0].startedAt, Date(timeIntervalSince1970: TimeInterval(Self.epoch + 300 + 4)))
        XCTAssertEqual(sent[0].durationSeconds, 8)
        XCTAssertTrue(sent[0].isPartial)
        XCTAssertEqual(self.held(), [])
        // The watch dropped a page here, and numbered its slabs without a gap.
        try await self.startOver()
        let received = Data(whole.dropFirst(cut).prefix(clip[5...10].reduce(0) { $0 + $1.count } - 40)) + clip[12...].reduce(Data(), +)
        try await self.sendInSlabs(received)
        sent = await self.journal.sent
        XCTAssertEqual(sent.map(\.durationSeconds), [5])
        let kept = try self.files().filter { $0.lastPathComponent.hasPrefix("slab_") }.sorted { $0.path < $1.path }
            .map { try XCTUnwrap(Slv3.parseSlv3(Data(contentsOf: $0))).payload }
        XCTAssertTrue(self.files().contains { $0.lastPathComponent.hasPrefix("aside_") })
        XCTAssertEqual(kept.reduce(Data(), +), received)
    }

    /// Sends `sound` as the end of a clip, numbered from 50 without a gap.
    private func sendInSlabs(_ sound: Data) async throws {
        let bytes = Array(sound)
        let parts = stride(from: 0, to: bytes.count, by: 700).map { Data(bytes[$0..<min($0 + 700, bytes.count)]) }
        for (n, part) in parts.enumerated() {
            let flags = n == 0 ? self.mark : n == parts.count - 1 ? self.end | self.ask : 0
            let answers = await self.acks(Slv3.encodeSlv3(
                flags: flags, segId: 1, seq: Int64(50 + n), segEpochSec: Self.epoch + 300,
                tzOffsetMin: 0, relMs: 12_000, payload: part, madeWith: Slv3.madeWithOthersWaiting
            ))
            XCTAssertEqual(answers, [Int64(50 + n)])
        }
    }
}
