// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust

/// The end of a clip a Garmin watch recorded, as a clip of its own. Its start went to another phone.
public struct GarminRest: Equatable, Sendable {
    public let skippedMilliseconds: Int64
    public let lengthMilliseconds: Int64
    /// Whole pages of it aren't in `audio`.
    public let leftOut: Bool
    public let audio: Data

    /// The shared code gave up, which says nothing about the sound.
    public struct GaveUp: Error {}

    /// `clip` is what came of it, and may begin in the middle of a page. Nil when no sound is left in it.
    public init?(clip: Data) throws {
        let raw = Array(clip).withUnsafeBufferPointer { solstone_garmin_rest($0.baseAddress, $0.count) }
        defer { solstone_notice_free_bytes(raw) }
        guard let start = raw.ptr, raw.len > 0 else { throw GaveUp() }
        let answer = UnsafeRawBufferPointer(start: start, count: raw.len)
        guard answer[0] != 0 else { return nil }
        let samples = [1, 9].map { UInt64(bigEndian: answer.loadUnaligned(fromByteOffset: $0, as: UInt64.self)) }
        self.skippedMilliseconds = Int64(samples[0] / 48)
        self.lengthMilliseconds = Int64(samples[1] / 48)
        self.leftOut = answer[0] == 2
        self.audio = Data(answer.dropFirst(17))
    }
}
