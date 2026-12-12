// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneRust

public enum StructuredExport: Sendable {
    case noMatch, transcript, unreadable, failed

    public static func recognize(_ ext: String, data: Data) -> Self {
        let format: Int32
        switch ext {
        case "json": format = 1
        case "csv": format = 2
        case "tsv": format = 3
        case "html": format = 4
        default: return .noMatch
        }
        return data.withUnsafeBytes { bytes in
            switch solstone_recognize(format, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count) {
            case 0: .noMatch
            case 1: .transcript
            case 2: .unreadable
            default: .failed
            }
        }
    }
}
