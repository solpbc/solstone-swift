// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

extension SolstoneSwiftApp {
    /// Default Garmin transport factory with no CoreBluetooth or ConnectIQ linkage.
    static func makeGarminTransportAdapter() -> any GarminTransportAdapting {
        NoopGarminTransportAdapter()
    }
}
