// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum WatchAwareBacklog: Equatable, Sendable {
    case known(Int)
    case partiallyUnknown(known: Int)

    init(_ count: Int, known: Bool) {
        self = known ? .known(count) : .partiallyUnknown(known: count)
    }

    var isKnown: Bool {
        if case .known = self { return true }
        return false
    }

    var countText: String? {
        guard self.knownCount > 0 else { return nil }
        return self.isKnown ? String(self.knownCount) : "\(self.knownCount)+"
    }

    var spokenCount: String {
        self.isKnown ? AppStrings.ios_home_waitingtosynccount(self.knownCount)
            : AppStrings.ios_home_waitingtosyncatleast(self.knownCount)
    }

    nonisolated var knownCount: Int {
        switch self {
        case .known(let count), .partiallyUnknown(let count):
            count
        }
    }
}
