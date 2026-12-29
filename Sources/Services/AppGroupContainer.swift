// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated enum AppGroupContainer {
    static let identifier = "group.app.solstone.swift"

    private struct DefaultURLCacheState: Sendable {
        var cachedURL: URL?
        var resolveCount: Int = 0
    }

    private static let defaultURLCache = OSAllocatedUnfairLock<DefaultURLCacheState>(initialState: DefaultURLCacheState())

    static var defaultResolveCount: Int {
        Self.defaultURLCache.withLock { $0.resolveCount }
    }

    @discardableResult
    static func resetDefaultURLCacheForTesting() -> Int {
        Self.defaultURLCache.withLock { state in
            state.cachedURL = nil
            return state.resolveCount
        }
    }

    static func rootURL(fileManager: FileManager = .default) throws -> URL {
        let isDefault = fileManager === FileManager.default
        if isDefault, let cached = Self.defaultURLCache.withLock({ $0.cachedURL }) {
            return cached
        }
        if isDefault {
            Self.defaultURLCache.withLock { $0.resolveCount += 1 }
        }
        guard let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: Self.identifier) else {
            throw AppGroupContainerError.unavailable(identifier: Self.identifier)
        }
        if isDefault {
            Self.defaultURLCache.withLock { $0.cachedURL = url }
        }
        return url
    }
}

nonisolated enum AppGroupContainerError: Error, Equatable, Sendable {
    case unavailable(identifier: String)
}
