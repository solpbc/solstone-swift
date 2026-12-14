// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// Compile stand-in for the live lane's `Sources/NoticeLive/NoticeLiveRuntime.swift`.
/// Delete this file in the commit that adds that type. Both define `NoticeLiveRuntime`.
/// This stand-in never resolves a notice, so a tap continues through `NoticeRecovery.interpret`.
nonisolated final class NoticeLiveRuntime: @unchecked Sendable {
    static let shared = NoticeLiveRuntime()

    private init() {}

    func retainColdTap(identifier: String, userInfo: [AnyHashable: Any]) -> Bool {
        _ = identifier
        _ = userInfo
        return false
    }

    func storeBecameReadable() {}
}
