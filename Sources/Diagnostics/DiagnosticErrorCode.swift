// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// An error as its domain and code, then each underlying error's, for the diagnostics export and
/// public log lines. Never the description: a file error's carries the file's path and name.
nonisolated enum DiagnosticErrorCode {
    static let maxDepth = 4

    static func describe(_ error: (any Error)?) -> String {
        guard let error else { return "none" }
        var parts: [String] = []
        var current: NSError? = error as NSError
        while let nsError = current, parts.count < Self.maxDepth {
            parts.append("\(nsError.domain) \(nsError.code)")
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " < ")
    }
}
