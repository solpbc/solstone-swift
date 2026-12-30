// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation

nonisolated enum FileFlush {
    /// Returns once what this file or folder holds would outlast a power cut.
    static func flush(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, Darwin.O_RDONLY)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { Darwin.close(descriptor) }
        if Darwin.fcntl(descriptor, F_FULLFSYNC) != 0, Darwin.fsync(descriptor) != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
