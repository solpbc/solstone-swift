// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneRust

public enum FolderEligibility: Sendable {
    case ignore, metadataOnly, content

    public static func delivery(selected: Bool, other: Bool, withinLimit: Bool, detailsOnly: Bool) -> Self {
        let decision = solstone_folder_delivery(selected, other, withinLimit, detailsOnly)
        guard decision.included else { return .ignore }
        return decision.content ? .content : .metadataOnly
    }
}
