// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// Shared 16 kHz mono PCM_S16LE WAV encoder/validator for Glow voice clips on iOS and watchOS.
nonisolated enum GlowWAVCodec {
    static let sampleRate: UInt32 = 16_000
    static let channelCount: UInt16 = 1
    static let bitsPerSample: UInt16 = 16
    static let bytesPerSample = 2
    static let maxSamplesPerClip = 960_000 // 60.0 s at 16 kHz
    static let maxPCMBytesPerClip = Self.maxSamplesPerClip * Self.bytesPerSample
    static let maxWAVBytesPerClip = 2 * 1024 * 1024

    static func encode(pcm: Data, sampleOffset: Int? = 0) throws -> Data {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: Self.bytesPerSample),
              pcm.count <= Self.maxPCMBytesPerClip
        else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        if let sampleOffset, sampleOffset < 0 {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        var wave = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
        }
        put(UInt32(pcm.count + (sampleOffset == nil ? 36 : 64)))
        wave.append(Data("WAVEfmt ".utf8))
        put(UInt32(16))
        put(UInt16(1))
        put(Self.channelCount)
        put(Self.sampleRate)
        put(Self.sampleRate * UInt32(Self.bytesPerSample))
        put(UInt16(Self.bytesPerSample))
        put(Self.bitsPerSample)
        wave.append(Data("data".utf8))
        put(UInt32(pcm.count))
        wave.append(pcm)
        guard let sampleOffset else { return wave }
        wave.append(contentsOf: "LIST".utf8)
        put(UInt32(20))
        wave.append(contentsOf: "glw1samp".utf8)
        put(UInt32(8))
        put(UInt64(sampleOffset))
        return wave
    }

    nonisolated struct InspectedWAV: Equatable, Sendable {
        let sampleCount: Int
        let sampleOffset: Int?
    }

    /// Validates a 16 kHz mono PCM_S16LE WAV clip (with optional trailing `LIST/glw1samp` chunk).
    static func inspect(_ data: Data) throws -> InspectedWAV {
        guard data.count >= 46, data.count <= Self.maxWAVBytesPerClip else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let bytes = Array(data)
        func readUInt16LE(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }
        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }
        func readUInt64LE(_ offset: Int) -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<8 {
                value |= UInt64(bytes[offset + index]) << (UInt64(index) * 8)
            }
            return value
        }
        func ascii(_ offset: Int, _ length: Int) -> String? {
            guard offset >= 0, length >= 0, offset <= bytes.count - length else { return nil }
            return String(bytes: bytes[offset..<(offset + length)], encoding: .ascii)
        }

        guard ascii(0, 4) == "RIFF", ascii(8, 4) == "WAVE" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let riffSize = Int(readUInt32LE(4))
        guard riffSize + 8 == bytes.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard ascii(12, 4) == "fmt ",
              readUInt32LE(16) == 16,
              readUInt16LE(20) == 1,
              readUInt16LE(22) == Self.channelCount,
              readUInt32LE(24) == Self.sampleRate,
              readUInt32LE(28) == Self.sampleRate * UInt32(Self.bytesPerSample),
              readUInt16LE(32) == UInt16(Self.bytesPerSample),
              readUInt16LE(34) == Self.bitsPerSample,
              ascii(36, 4) == "data"
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let dataSize = Int(readUInt32LE(40))
        guard dataSize > 0, dataSize.isMultiple(of: Self.bytesPerSample),
              dataSize <= Self.maxPCMBytesPerClip,
              44 + dataSize <= bytes.count
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let sampleCount = dataSize / Self.bytesPerSample
        let tailOffset = 44 + dataSize
        if tailOffset == bytes.count {
            return InspectedWAV(sampleCount: sampleCount, sampleOffset: nil)
        }
        guard tailOffset + 28 == bytes.count,
              ascii(tailOffset, 4) == "LIST",
              readUInt32LE(tailOffset + 4) == 20,
              ascii(tailOffset + 8, 8) == "glw1samp",
              readUInt32LE(tailOffset + 16) == 8
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let rawOffset = readUInt64LE(tailOffset + 20)
        guard rawOffset <= UInt64(Int.max) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return InspectedWAV(sampleCount: sampleCount, sampleOffset: Int(rawOffset))
    }
}
