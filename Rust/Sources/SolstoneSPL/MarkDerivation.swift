// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust

public struct MarkColorSpec: Sendable, Equatable, Decodable {
    public let name: String
    public let hex: String

    public init(name: String, hex: String) {
        self.name = name
        self.hex = hex
    }
}

public struct MarkIconSpec: Sendable, Equatable, Decodable {
    public let name: String
    public let svg: String
    public let color: MarkColorSpec
    public let rot: Int

    public init(name: String, svg: String, color: MarkColorSpec, rot: Int) {
        self.name = name
        self.svg = svg
        self.color = color
        self.rot = rot
    }
}

public struct MarkRenderSpec: Sendable, Equatable, Decodable {
    public let icon1: MarkIconSpec
    public let icon2: MarkIconSpec
    public let words: [String]

    public init(icon1: MarkIconSpec, icon2: MarkIconSpec, words: [String]) {
        self.icon1 = icon1
        self.icon2 = icon2
        self.words = words
    }
}

public enum MarkError: Error, Sendable, Equatable {
    case invalidJournalID
    case hashFailed(code: Int32)
}

private struct DeriveMarkRequest: Encodable {
    let jid: String
}

private struct DeriveMarkResponse: Decodable {
    let icon1: MarkIconSpec
    let icon2: MarkIconSpec
    let words: [String]
}

/// Synchronously derives the canonical journal mark via shared Rust (`spl_derive_mark`).
public func markFromJournalID(_ journalID: String) throws -> MarkRenderSpec {
    do {
        let resp: DeriveMarkResponse = try FFIBridge.callJSON(
            DeriveMarkRequest(jid: journalID),
            spl_derive_mark
        )
        return MarkRenderSpec(icon1: resp.icon1, icon2: resp.icon2, words: resp.words)
    } catch let error as SPLFFIError {
        if error.code == "mark_error", error.message.lowercased().contains("journal id") {
            throw MarkError.invalidJournalID
        }
        throw MarkError.hashFailed(code: -1)
    }
}

/// Derives the canonical journal mark off the MainActor and Swift cooperative pool.
public func deriveMark(fromJournalID journalID: String) async throws -> MarkRenderSpec {
    try await FFIBridge.runBlocking {
        try markFromJournalID(journalID)
    }
}
