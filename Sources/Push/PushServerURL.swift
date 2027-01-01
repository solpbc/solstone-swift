// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum PushServerURL {
    static func url(path: String, localPort: Int) -> URL? {
        guard var components = URLComponents(
            url: self.baseURL(localPort: localPort),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }

        components.path = path
        return components.url
    }

    static func baseURL(localPort: Int) -> URL {
        let processInfo = ProcessInfo.processInfo

        if processInfo.arguments.contains("--integration-test"),
           let mockPort = Int(processInfo.environment["MOCK_PUSH_PORT"] ?? "")
        {
            return URL(string: "http://127.0.0.1:\(mockPort)")!
        }

        return URL(string: "http://127.0.0.1:\(localPort)")!
    }
}
