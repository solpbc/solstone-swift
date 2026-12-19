// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation

nonisolated struct PhoneAudioFormat: Sendable, Equatable {
    let frames: Int64
    let sampleRate: Double
    let channels: AVAudioChannelCount
    let formatID: AudioFormatID

    init(frames: Int64, format: AVAudioFormat) {
        self.frames = frames
        self.sampleRate = format.sampleRate
        self.channels = format.channelCount
        self.formatID = format.streamDescription.pointee.mFormatID
    }

    /// The old writer counted time at the tap rate but labelled samples as 16 kHz.
    /// A mixed-rate tap can mimic a single rate. These counts never authorize a repair.
    func mismatch(stored: TimeInterval) -> TransferSegmentRepair.AudioIssue {
        guard sampleRate == 16_000, channels == 1, formatID == kAudioFormatMPEG4AAC else { return .format }
        guard stored > 1 else { return .floor }
        let count = Double(frames)
        func matches(_ rate: Double) -> Bool { abs(count - stored * rate) <= 1_024 }
        if matches(48_000) { return .rate48 }
        if matches(44_100) { return .rate44 }
        if matches(24_000) { return .rate24 }
        if matches(8_000) { return .rate8 }
        if matches(16_000) { return .rounding }
        return count < stored * 16_000 ? .shorter : .mixed
    }
}
