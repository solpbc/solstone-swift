// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

extension SolstoneSwiftApp {
    /// Live Garmin Connect IQ transport factory. Initialization stays strictly lazy until a Garmin
    /// watch is linked so owners without a Garmin watch never trigger Bluetooth permission prompts.
    static func makeGarminTransportAdapter() -> any GarminTransportAdapting {
        LiveGarminConnectIQAdapter.shared
    }
}
