// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import AVFoundation
import Foundation
import os

nonisolated private let mobileSegmentDurationLog = Logger(subsystem: "app.solstone.swift", category: "mobile-segment-duration")

nonisolated enum MobileSegmentAudioContainerVerdict: Sendable, Equatable {
    case decodable(TimeInterval?)
    case permanentlyUndecodable(domain: String, code: Int)
    case unknownOrTransient(domain: String, code: Int)
}

/// What a saved recording's container says about it.
nonisolated enum MobileSegmentContainerProbe: Sendable, Equatable {
    case playable(TimeInterval)
    /// Read, with nothing in it to play: empty, damaged, or cut before its first sample.
    case unplayable
    /// Could not be read just now. The file stays where it is for a later try.
    case unreadable

    var seconds: TimeInterval? {
        if case .playable(let seconds) = self { return seconds }
        return nil
    }
}

enum MobileSegmentDuration {
    nonisolated static let rotationCeiling: TimeInterval = 300

    static func bounded(container: TimeInterval?, elapsed: TimeInterval) -> TimeInterval {
        if let container, container.isFinite, container > 0 {
            return min(container, Self.rotationCeiling)
        }
        return min(max(elapsed, 1), Self.rotationCeiling)
    }

    nonisolated static func probeContainerDuration(at url: URL) async -> TimeInterval? {
        await self.probeContainer(at: url).seconds
    }

    nonisolated static func probeContainer(at url: URL) async -> MobileSegmentContainerProbe {
        // A file that can't be opened and read to its end says nothing about what is in it.
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size > 0 else { return .unplayable }
            try handle.seek(toOffset: size - 1)
            guard try handle.read(upToCount: 1)?.count == 1 else { return .unreadable }
        } catch {
            mobileSegmentDurationLog.debug("container not readable now file=\(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            return .unreadable
        }

        let probeURL: URL
        let tempSymlink: URL?
        if url.pathExtension == "part" {
            let innerExt = url.deletingPathExtension().pathExtension
            let symlinkExt = innerExt.isEmpty ? "mp4" : innerExt
            let symlink = FileManager.default.temporaryDirectory
                .appendingPathComponent("probe-\(UUID().uuidString).\(symlinkExt)", isDirectory: false)
            do {
                try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
            } catch {
                // Under its own name a part is not recognized, whatever is in it.
                return .unreadable
            }
            tempSymlink = symlink
            probeURL = symlink
        } else {
            tempSymlink = nil
            probeURL = url
        }
        defer {
            if let tempSymlink {
                try? FileManager.default.removeItem(at: tempSymlink)
            }
        }

        do {
            return self.containerProbe(duration: CMTimeGetSeconds(try await AVURLAsset(url: probeURL).load(.duration)), error: nil)
        } catch {
            mobileSegmentDurationLog.debug("container duration probe failed file=\(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
            return self.containerProbe(duration: nil, error: error)
        }
    }

    /// Only the two errors that mean "this is not a recording" count as unplayable. Any other
    /// error, a cancelled read included, leaves the question open.
    nonisolated static func containerProbe(duration: TimeInterval?, error: (any Error)?) -> MobileSegmentContainerProbe {
        if let error {
            let nsError = error as NSError
            let notARecording = [AVError.Code.fileFailedToParse.rawValue, AVError.Code.fileFormatNotRecognized.rawValue]
            return nsError.domain == AVFoundationErrorDomain && notARecording.contains(nsError.code) ? .unplayable : .unreadable
        }
        // A length that isn't a number is no answer.
        guard let duration, duration.isFinite else { return .unreadable }
        return duration > 0 ? .playable(duration) : .unplayable
    }

    nonisolated static func audioContainerVerdict(duration: TimeInterval?, error: (any Error)?) -> MobileSegmentAudioContainerVerdict {
        guard let error else {
            if let duration, duration.isFinite, duration > 0 {
                return .decodable(duration)
            }
            return .decodable(nil)
        }
        let nsError = error as NSError
        if nsError.domain == AVFoundationErrorDomain, nsError.code == -11829 {
            return .permanentlyUndecodable(domain: nsError.domain, code: nsError.code)
        }
        return .unknownOrTransient(domain: nsError.domain, code: nsError.code)
    }

    nonisolated static func classifyAudioContainer(at url: URL) async -> MobileSegmentAudioContainerVerdict {
        do {
            let seconds = CMTimeGetSeconds(try await AVURLAsset(url: url).load(.duration))
            return self.audioContainerVerdict(duration: seconds, error: nil)
        } catch {
            return self.audioContainerVerdict(duration: nil, error: error)
        }
    }
}
