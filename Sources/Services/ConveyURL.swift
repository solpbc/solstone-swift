// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// Builds loopback URLs into the connected journal's convey web UI, presented
/// in-app via `InAppJournalView`.
nonisolated enum ConveyURL {
    /// Journal root (`/`). Returns nil when there is no live loopback port.
    static func rootURL(activeLocalPort: Int?) -> URL? {
        guard let port = activeLocalPort else { return nil }
        return self.url(localPort: port, path: "/")
    }

    static func url(localPort: Int, path: String) -> URL? {
        guard (1...65535).contains(localPort),
              !path.isEmpty,
              !path.utf8.contains(0x0D),
              !path.utf8.contains(0x0A),
              !path.hasPrefix("//"),
              var components = URLComponents(url: self.baseURL(localPort: localPort), resolvingAgainstBaseURL: false),
              let target = URLComponents(string: path),
              target.scheme == nil,
              target.host == nil,
              target.user == nil,
              target.password == nil,
              target.percentEncodedPath.hasPrefix("/"),
              !target.percentEncodedPath.hasPrefix("//")
        else {
            return nil
        }
        components.percentEncodedPath = target.percentEncodedPath
        components.percentEncodedQuery = target.percentEncodedQuery
        components.percentEncodedFragment = target.percentEncodedFragment
        return components.url
    }

    private static func baseURL(localPort: Int) -> URL {
        let processInfo = ProcessInfo.processInfo

        if processInfo.arguments.contains("--integration-test"),
           let mockPort = Int(processInfo.environment["MOCK_CONVEY_PORT"] ?? "")
        {
            return URL(string: "http://127.0.0.1:\(mockPort)")!
        }

        return URL(string: "http://127.0.0.1:\(localPort)")!
    }
}
