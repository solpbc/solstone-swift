// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

nonisolated enum GarminBluetoothState: Equatable, Sendable {
    case unknown
    case poweredOn
    case poweredOff
    case unauthorized
    /// Blocked by a device restriction the owner can't lift from the app's own settings.
    case restricted
    case unsupported
}

nonisolated enum GarminConnectionStatus: Equatable, Sendable {
    case unlinked
    case invalidDevice
    case notFound
    case bluetoothNotReady
    case notConnected
    case connectedAwaitingCharacteristics
    case ready
}

nonisolated enum GarminInstalledAppStatus: Equatable, Sendable {
    case unknown
    case installed(version: Int)
    case notInstalled
}

nonisolated enum GarminSendOutcome: Equatable, Sendable {
    case success
    case failure(String)
}

nonisolated enum GarminTransportEvent: Sendable {
    case connectMobileMissing
    case bluetoothStateChanged(GarminBluetoothState)
    case connectionStatusChanged(deviceUUID: String, status: GarminConnectionStatus)
    case appStatusChanged(deviceUUID: String, status: GarminInstalledAppStatus)
    case messageReceived(device: GarminDeviceDescriptor, rawData: Data)
}

/// Transport seam isolating the pure-Swift Garmin courier from the Garmin Connect IQ iOS SDK.
/// Default builds ship `NoopGarminTransportAdapter` (zero `CoreBluetooth` linkage); builds with the
/// Garmin Bluetooth companion enabled plug in the live `ConnectIQ` adapter.
nonisolated protocol GarminTransportAdapting: AnyObject, Sendable {
    /// Whether this transport can actually link a Garmin watch. `false` keeps Garmin setup links
    /// inert, so an owner who opens one sees no Watch page and no home-screen change.
    var canLinkWatch: Bool { get }
    var isConnectMobileInstalled: Bool { get }
    var bluetoothState: GarminBluetoothState { get }
    var connectionStatus: GarminConnectionStatus { get }
    var watchAppStatus: GarminInstalledAppStatus { get }
    var onEvent: (@Sendable (GarminTransportEvent) -> Void)? { get set }

    func restoreIfSavedDevice(_ device: GarminDeviceDescriptor)
    func requestDeviceSelection()
    func openAppStoreForConnectMobile()
    func openConnectIQStore(for device: GarminDeviceDescriptor)
    func parseDeviceSelectionCallback(_ url: URL) -> GarminDeviceDescriptor?
    func registerDevice(_ device: GarminDeviceDescriptor)
    func reconnectDevice(_ device: GarminDeviceDescriptor)
    func refreshAppStatus(for device: GarminDeviceDescriptor)
    func sendAck(
        _ payload: [String: Any],
        to device: GarminDeviceDescriptor,
        completion: @escaping @Sendable (GarminSendOutcome) -> Void
    )
}

nonisolated extension GarminTransportAdapting {
    func reconnectDevice(_ device: GarminDeviceDescriptor) {
        self.registerDevice(device)
    }
}

nonisolated final class NoopGarminTransportAdapter: GarminTransportAdapting, @unchecked Sendable {
    var canLinkWatch: Bool { false }
    var isConnectMobileInstalled: Bool { false }
    var bluetoothState: GarminBluetoothState { .unknown }
    var connectionStatus: GarminConnectionStatus { .unlinked }
    var watchAppStatus: GarminInstalledAppStatus { .unknown }
    var onEvent: (@Sendable (GarminTransportEvent) -> Void)?

    func restoreIfSavedDevice(_ device: GarminDeviceDescriptor) {}
    func requestDeviceSelection() {
        self.onEvent?(.connectMobileMissing)
    }
    func openAppStoreForConnectMobile() {}
    func openConnectIQStore(for device: GarminDeviceDescriptor) {}
    func parseDeviceSelectionCallback(_ url: URL) -> GarminDeviceDescriptor? { nil }
    func registerDevice(_ device: GarminDeviceDescriptor) {}
    func refreshAppStatus(for device: GarminDeviceDescriptor) {}
    func sendAck(
        _ payload: [String: Any],
        to device: GarminDeviceDescriptor,
        completion: @escaping @Sendable (GarminSendOutcome) -> Void
    ) {
        completion(.failure("transport_unavailable"))
    }
}
