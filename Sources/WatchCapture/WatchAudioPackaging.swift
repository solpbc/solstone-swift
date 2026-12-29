// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Foundation

/// Record self-framing AAC until stop or process exit. Only M4A is relayed.
nonisolated enum WatchAudioPackaging {
    static func recordingURL(for output: URL) -> URL {
        output.deletingPathExtension().appendingPathExtension("aac")
    }

    /// Rebuilding from the same packets is safe after a kill on either side of rename.
    static func publish(_ input: URL, to output: URL) throws -> TimeInterval? {
        let data = try Data(contentsOf: input, options: .mappedIfSafe)
        guard !data.isEmpty else {
            // Preserve the normal empty-start policy without replacing existing audio.
            try FileManager.default.moveItem(at: input, to: output)
            return nil
        }
        let (file, frames) = try package(data)
        let temporary = output.deletingLastPathComponent().appendingPathComponent(".packing.m4a")
        try file.write(to: temporary, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let audio = try AVAudioFile(forReading: temporary)
        // AVAudioFile may strip the AAC encoder's 2,112 priming frames.
        // Check actual decoding before deleting the only copy of the packets.
        guard audio.length > 0, audio.fileFormat.sampleRate == 16_000,
              audio.length == frames || audio.length == frames - 2112,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 16_384)
        else { throw CocoaError(.fileReadCorruptFile) }
        var decoded: AVAudioFramePosition = 0
        while decoded < audio.length {
            try audio.read(into: buffer)
            guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
            decoded += AVAudioFramePosition(buffer.frameLength)
        }
        guard decoded == audio.length else { throw CocoaError(.fileReadCorruptFile) }
        guard rename(temporary.path, output.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try FileManager.default.removeItem(at: input)
        return Double(audio.length) / audio.fileFormat.sampleRate
    }

    /// AudioToolbox and AVAssetWriter are unavailable on watchOS. Store one
    /// contiguous chunk of compressed samples, with one size per AAC packet.
    static func package(_ data: Data) throws -> (file: Data, frames: AVAudioFramePosition) {
        var samples = Data()
        var sizes = Data()
        var offset = 0
        while offset + 7 <= data.count {
            guard let length = packetLength(data, at: offset) else { throw CocoaError(.fileReadCorruptFile) }
            if length > data.count - offset {
                // A later complete packet means a damaged length could hide
                // recoverable audio. Only discard an unambiguous torn tail.
                for next in (offset + 1)..<(data.count - 6) where data[next] == 0xff {
                    if let size = packetLength(data, at: next), size <= data.count - next {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
                break
            }
            samples.append(data[(offset + 7)..<(offset + length)])
            sizes.append(word(UInt32(length - 7)))
            offset += length
        }
        guard !samples.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let count = UInt32(sizes.count / 4)
        let duration = count * 1024
        let ftyp = box("ftyp", Data("M4A ".utf8), word(0), Data("M4A isommp42".utf8))
        let stbl = box("stbl",
            box("stsd", word(0, 1), audioDescription),
            box("stts", word(0, 1, count, 1024)),
            box("stsc", word(0, 1, 1, count, 1)),
            box("stsz", word(0, 0, count), sizes),
            box("stco", word(0, 1, UInt32(ftyp.count + 8)))
        )
        let dinf = box("dinf", box("dref", word(0, 1), box("url ", word(1))))
        let minf = box("minf", box("smhd", word(0, 0)), dinf, stbl)
        let mdia = box("mdia",
            box("mdhd", word(0, 0, 0, 16_000, duration, 0x55c40000)), // und
            box("hdlr", word(0, 0), Data("soun".utf8), Data(count: 13)),
            minf
        )
        let matrix = word(0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000)
        let tkhd = box("tkhd", word(7, 0, 0, 1, 0, duration, 0, 0, 0, 0x01000000), matrix, word(0, 0))
        let mvhd = box("mvhd", word(0, 0, 0, 16_000, duration, 0x10000, 0x01000000, 0, 0),
                       matrix, Data(count: 24), word(2))
        return (ftyp + box("mdat", samples) + box("moov", mvhd, box("trak", tkhd, mdia)), AVAudioFramePosition(duration))
    }

    private static func packetLength(_ data: Data, at offset: Int) -> Int? {
        // Either MPEG ID, no CRC, AAC-LC, 16 kHz mono, one raw block.
        guard data[offset] == 0xff, data[offset + 1] & 0xf7 == 0xf1,
              data[offset + 2] & 0xfd == 0x60, data[offset + 3] >> 6 == 1,
              data[offset + 6] & 3 == 0 else { return nil }
        let length = (Int(data[offset + 3] & 3) << 11)
            | (Int(data[offset + 4]) << 3) | Int(data[offset + 5] >> 5)
        return length > 7 ? length : nil
    }

    // MPEG-4 elementary stream descriptor. AudioSpecificConfig 0x1408
    // is object type 2 (AAC-LC), frequency index 8, channel configuration 1.
    private static let audioDescription = box("mp4a",
        word(0, 1, 0, 0, 0x00010010, 0, 16_000 << 16),
        box("esds", word(0), Data([
            0x03, 25, 0, 1, 0,
            0x04, 17, 0x40, 0x15, 0, 0x20, 0,
            0, 0, 0, 0, 0, 0, 0x7d, 0,
            0x05, 2, 0x14, 0x08,
            0x06, 1, 2
        ]))
    )

    private static func word(_ values: UInt32...) -> Data {
        values.map(\.bigEndian).withUnsafeBytes { Data($0) }
    }

    private static func box(_ name: String, _ fields: Data...) -> Data {
        var result = word(UInt32(8 + fields.reduce(0) { $0 + $1.count }))
        result.append(contentsOf: name.utf8)
        for field in fields { result.append(field) }
        return result
    }
}
