// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust

/// A Garmin watch's glow messages, kept in one folder until a glow is whole. Every call writes to that
/// folder and waits for the disk, so call it away from the main thread. A glow that is ready waits in
/// `sealed`.
public struct GarminGlowInbox: Sendable {
    /// Every glow message is at least this long, and the start of one is enough to ask where its item stands.
    public static let headerLength = 82

    public enum Kind: String, Decodable, Sendable { case voice, note, end, hello, words }
    public enum Took: String, Decodable, Sendable { case nothing, item, glow }

    /// Something that failed and left a thing waiting, here or on the watch.
    public struct Problem: Decodable, Equatable, Sendable {
        public let at: String
        public let error: String
    }

    public struct Heard: Decodable, Equatable, Sendable {
        public let kind: Kind
        public let reply: Bool
        public let background: Bool
        /// The piece of the words that is wanted, for `words`.
        public let part: Int
        public let item: String
        public let took: Took
        public let problems: [Problem]
    }

    public struct Standing: Decodable, Equatable, Sendable {
        public let item: String
        public let next: Int
        public let done: Bool
    }

    private struct Left: Decodable { let problems: [Problem] }

    private let root: [UInt8]

    public init(root: URL) {
        self.root = Array(root.path(percentEncoded: false).utf8)
    }

    public static func isGlow(_ message: Data) -> Bool {
        message.starts(with: Array("SLG1".utf8))
    }

    /// Nil when the message isn't one to answer.
    public func receive(_ message: Data, now: Date) -> Heard? {
        self.call(message) { solstone_garmin_glow_receive($0.baseAddress, $0.count, $1.baseAddress, $1.count, Self.milliseconds(now)) }
    }

    /// Ask right before the watch is told: it deletes its only copy of an item that is done.
    public func standing(_ message: Data) -> Standing? {
        self.call(message) { solstone_garmin_glow_standing($0.baseAddress, $0.count, $1.baseAddress, $1.count) }
    }

    /// Finishes what was stopped halfway, and makes a glow of every window that is ready. Nil when it gave up.
    public func leave(now: Date) -> [Problem]? {
        let left: Left? = self.call(Data()) { path, _ in
            solstone_garmin_glow_leave(path.baseAddress, path.count, Self.milliseconds(now))
        }
        return left?.problems
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    private func call<Answer: Decodable>(
        _ message: Data,
        _ ask: (UnsafeBufferPointer<UInt8>, UnsafeBufferPointer<UInt8>) -> SolstoneNoticeBytes
    ) -> Answer? {
        let raw = self.root.withUnsafeBufferPointer { path in
            Array(message).withUnsafeBufferPointer { ask(path, $0) }
        }
        defer { solstone_notice_free_bytes(raw) }
        guard let start = raw.ptr, raw.len > 0 else { return nil }
        return try? JSONDecoder().decode(Answer.self, from: Data(bytes: start, count: raw.len))
    }
}
