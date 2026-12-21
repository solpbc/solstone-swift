// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@preconcurrency import ConnectIQ
import CoreBluetooth
import Foundation
import UIKit
import os

nonisolated private let garminAdapterLog = Logger(subsystem: "app.solstone.swift", category: "garmin-sdk")

/// Live Garmin Connect IQ iOS SDK (1.8.0) transport adapter.
///
/// Privacy & concurrency invariants:
/// - `ConnectIQ.sharedInstance()` is initialized lazily ONLY when the owner explicitly activates
///   Garmin watch setup or a persisted Garmin device record already exists on disk.
/// - Non-Garmin owners never allocate a `CBCentralManager` and never see a Bluetooth prompt.
/// - Marked `nonisolated` with `@Sendable` SDK closures so CoreBluetooth / ConnectIQ callbacks
///   on background queues never trap under Swift 6 default MainActor isolation.
nonisolated final class LiveGarminConnectIQAdapter: NSObject,
    GarminTransportAdapting,
    IQDeviceEventDelegate,
    IQAppMessageDelegate,
    IQUIOverrideDelegate,
    @unchecked Sendable
{
    static let shared = LiveGarminConnectIQAdapter()

    private static let urlScheme = "solstone"
    private static let stateRestorationIdentifier = "app.solstone.swift.garmin"
    private static let gcmProbeURL = URL(string: "gcm-ciq://")!

    private let lock = NSLock()
    private var isInitialized = false
    private var cachedConnectMobileInstalled = true
    private var activeDescriptor: GarminDeviceDescriptor?
    private var activeIQDevice: IQDevice?
    private var activeIQApp: IQApp?
    private var registeredDeviceUUID: String?
    private var characteristicsReadyUUID: String?
    private var currentConnectionStatus: GarminConnectionStatus = .unlinked
    private var currentWatchAppStatus: GarminInstalledAppStatus = .unknown
    private var eventHandler: (@Sendable (GarminTransportEvent) -> Void)?

    private override init() {
        super.init()
    }

    var onEvent: (@Sendable (GarminTransportEvent) -> Void)? {
        get {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.eventHandler
        }
        set {
            self.lock.lock()
            self.eventHandler = newValue
            let status = self.currentConnectionStatus
            let uuid = self.registeredDeviceUUID
            let appStatus = self.currentWatchAppStatus
            self.lock.unlock()

            if let uuid, let newValue {
                newValue(.bluetoothStateChanged(self.bluetoothState))
                newValue(.connectionStatusChanged(deviceUUID: uuid, status: status))
                newValue(.appStatusChanged(deviceUUID: uuid, status: appStatus))
            }
        }
    }

    var canLinkWatch: Bool { true }

    var isConnectMobileInstalled: Bool {
        if Thread.isMainThread {
            let installed = MainActor.assumeIsolated {
                UIApplication.shared.canOpenURL(Self.gcmProbeURL)
            }
            self.lock.lock()
            self.cachedConnectMobileInstalled = installed
            self.lock.unlock()
            return installed
        }
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.cachedConnectMobileInstalled
    }

    var bluetoothState: GarminBluetoothState {
        // CBManager.authorization is a class property that never allocates CBCentralManager
        // and never triggers the iOS Bluetooth permission dialog.
        let status: GarminConnectionStatus = {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.currentConnectionStatus
        }()
        switch CBManager.authorization {
        case .denied:
            return .unauthorized
        case .restricted:
            return .restricted
        case .allowedAlways:
            return status == .bluetoothNotReady ? .poweredOff : .poweredOn
        case .notDetermined:
            return status == .bluetoothNotReady ? .poweredOff : .unknown
        @unknown default:
            return .unknown
        }
    }

    var connectionStatus: GarminConnectionStatus {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.currentConnectionStatus
    }

    var watchAppStatus: GarminInstalledAppStatus {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.currentWatchAppStatus
    }

    /// Invoked synchronously from `AppDelegate.application(_:didFinishLaunchingWithOptions:)`
    /// before returning `true` so CoreBluetooth state restoration attaches immediately when iOS
    /// relaunches the app in the background for a saved Garmin watch. Strictly no-op with zero
    /// SDK calls when no Garmin watch is linked or when running under XCTest.
    func restoreSynchronouslyIfSavedDevice(contactStore: GarminWatchContactStore = GarminWatchContactStore()) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        let record = contactStore.load()
        guard record.isActivated, let device = record.device else {
            return
        }
        self.restoreIfSavedDevice(device)
    }

    func restoreIfSavedDevice(_ device: GarminDeviceDescriptor) {
        self.registerDevice(device)
    }

    func requestDeviceSelection() {
        guard let sdk = self.ensureInitialized() else { return }
        if !self.isConnectMobileInstalled {
            self.emit(.connectMobileMissing)
            return
        }
        sdk.showDeviceSelection()
    }

    func openAppStoreForConnectMobile() {
        guard let sdk = self.ensureInitialized() else { return }
        sdk.showAppStoreForConnectMobile()
    }

    func openConnectIQStore(for device: GarminDeviceDescriptor) {
        guard let sdk = self.ensureInitialized(),
              let iqDevice = self.resolveIQDevice(for: device),
              let iqApp = self.makeIQApp(for: iqDevice)
        else {
            return
        }
        sdk.showStore(for: iqApp)
    }

    func parseDeviceSelectionCallback(_ url: URL) -> GarminDeviceDescriptor? {
        guard let sdk = self.ensureInitialized(),
              let devices = sdk.parseDeviceSelectionResponse(from: url) as? [IQDevice],
              let selected = devices.first,
              let uuid = selected.uuid
        else {
            return nil
        }
        let archived = try? NSKeyedArchiver.archivedData(
            withRootObject: selected,
            requiringSecureCoding: true
        )
        return GarminDeviceDescriptor(
            uuid: uuid.uuidString,
            friendlyName: selected.friendlyName,
            modelName: selected.modelName,
            partNumber: selected.partNumber,
            archivedDeviceData: archived
        )
    }

    func registerDevice(_ device: GarminDeviceDescriptor) {
        let normalizedUUID = device.uuid.lowercased()
        self.lock.lock()
        let alreadyRegistered = self.registeredDeviceUUID == normalizedUUID && self.activeIQDevice != nil
        self.lock.unlock()
        if alreadyRegistered {
            return
        }

        guard let sdk = self.ensureInitialized(),
              let iqDevice = self.resolveIQDevice(for: device),
              let iqApp = self.makeIQApp(for: iqDevice)
        else {
            self.lock.lock()
            self.currentConnectionStatus = .invalidDevice
            self.lock.unlock()
            self.emit(.connectionStatusChanged(deviceUUID: device.uuid, status: .invalidDevice))
            return
        }

        sdk.unregister(forAllDeviceEvents: self)
        sdk.unregister(forAllAppMessages: self)

        self.lock.lock()
        self.activeDescriptor = device
        self.activeIQDevice = iqDevice
        self.activeIQApp = iqApp
        self.registeredDeviceUUID = normalizedUUID
        self.characteristicsReadyUUID = nil
        self.currentWatchAppStatus = .unknown
        self.lock.unlock()

        sdk.register(forDeviceEvents: iqDevice, delegate: self)
        sdk.register(forAppMessages: iqApp, delegate: self)

        let rawStatus = sdk.getDeviceStatus(iqDevice)
        let mapped = self.mapDeviceStatus(rawStatus, uuid: normalizedUUID)
        self.lock.lock()
        self.currentConnectionStatus = mapped
        self.lock.unlock()

        garminAdapterLog.notice("registered Garmin device uuid=\(device.uuid, privacy: .public) status=\(String(describing: mapped), privacy: .public)")
        self.emit(.bluetoothStateChanged(self.bluetoothState))
        self.emit(.connectionStatusChanged(deviceUUID: device.uuid, status: mapped))
    }

    func reconnectDevice(_ device: GarminDeviceDescriptor) {
        self.lock.lock()
        self.registeredDeviceUUID = nil
        self.activeIQDevice = nil
        self.activeIQApp = nil
        self.characteristicsReadyUUID = nil
        self.lock.unlock()
        self.registerDevice(device)
    }

    func refreshAppStatus(for device: GarminDeviceDescriptor) {
        guard let sdk = self.ensureInitialized() else { return }
        let iqApp: IQApp? = {
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.registeredDeviceUUID == device.uuid.lowercased(), let existing = self.activeIQApp {
                return existing
            }
            return nil
        }() ?? self.resolveIQDevice(for: device).flatMap { self.makeIQApp(for: $0) }

        guard let iqApp else { return }
        let deviceUUID = device.uuid
        sdk.getAppStatus(iqApp) { @Sendable [weak self] appStatus in
            guard let self else { return }
            let mapped: GarminInstalledAppStatus
            if let appStatus {
                mapped = appStatus.isInstalled ? .installed(version: Int(appStatus.version)) : .notInstalled
            } else {
                mapped = .unknown
            }
            self.lock.lock()
            self.currentWatchAppStatus = mapped
            self.lock.unlock()
            self.emit(.appStatusChanged(deviceUUID: deviceUUID, status: mapped))
        }
    }

    func sendAck(
        _ payload: [String: Any],
        to device: GarminDeviceDescriptor,
        completion: @escaping @Sendable (GarminSendOutcome) -> Void
    ) {
        guard let sdk = self.ensureInitialized() else {
            completion(.failure("sdk_unavailable"))
            return
        }
        let iqApp: IQApp? = {
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.registeredDeviceUUID == device.uuid.lowercased(), let existing = self.activeIQApp {
                return existing
            }
            return nil
        }() ?? self.resolveIQDevice(for: device).flatMap { self.makeIQApp(for: $0) }

        guard let iqApp else {
            completion(.failure("invalid_device"))
            return
        }

        sdk.sendMessage(
            payload as NSDictionary,
            to: iqApp,
            progress: { @Sendable _, _ in },
            completion: { @Sendable result in
                if result == .success {
                    completion(.success)
                } else {
                    completion(.failure("iq_send_result_\(result.rawValue)"))
                }
            }
        )
    }

    // MARK: - IQUIOverrideDelegate

    func needsToInstallConnectMobile() {
        self.lock.lock()
        self.cachedConnectMobileInstalled = false
        self.lock.unlock()
        self.emit(.connectMobileMissing)
    }

    // MARK: - IQDeviceEventDelegate

    func deviceStatusChanged(_ device: IQDevice!, status: IQDeviceStatus) {
        guard let device, let uuid = device.uuid?.uuidString else { return }
        let normalized = uuid.lowercased()
        let mapped = self.mapDeviceStatus(status, uuid: normalized)

        self.lock.lock()
        if status != .connected {
            if self.characteristicsReadyUUID == normalized {
                self.characteristicsReadyUUID = nil
            }
        }
        self.currentConnectionStatus = mapped
        self.lock.unlock()

        garminAdapterLog.info("Garmin deviceStatusChanged uuid=\(uuid, privacy: .public) mapped=\(String(describing: mapped), privacy: .public)")
        self.emit(.bluetoothStateChanged(self.bluetoothState))
        self.emit(.connectionStatusChanged(deviceUUID: uuid, status: mapped))
    }

    func deviceCharacteristicsDiscovered(_ device: IQDevice!) {
        guard let device, let uuid = device.uuid?.uuidString else { return }
        let normalized = uuid.lowercased()

        self.lock.lock()
        self.characteristicsReadyUUID = normalized
        self.currentConnectionStatus = .ready
        let descriptor = self.activeDescriptor ?? GarminDeviceDescriptor(
            uuid: uuid,
            friendlyName: device.friendlyName,
            modelName: device.modelName,
            partNumber: device.partNumber
        )
        self.lock.unlock()

        garminAdapterLog.notice("Garmin deviceCharacteristicsDiscovered uuid=\(uuid, privacy: .public)")
        self.emit(.bluetoothStateChanged(self.bluetoothState))
        self.emit(.connectionStatusChanged(deviceUUID: uuid, status: .ready))
        self.refreshAppStatus(for: descriptor)
    }

    // MARK: - IQAppMessageDelegate

    func receivedMessage(_ message: Any!, from app: IQApp!) {
        guard let app,
              GarminSlv3Protocol.matchesSolstoneAppID(app.uuid?.uuidString)
        else {
            return
        }
        let rawData: Data
        if let data = message as? Data {
            rawData = data
        } else if let nsData = message as? NSData {
            rawData = Data(referencing: nsData)
        } else if let numbers = message as? [NSNumber] {
            rawData = Data(numbers.map { UInt8(truncating: $0) })
        } else {
            garminAdapterLog.warning("ignoring unsupported Garmin message payload type")
            return
        }

        let (descriptor, promotedToReady): (GarminDeviceDescriptor, Bool) = {
            self.lock.lock()
            defer { self.lock.unlock() }
            let resolved: GarminDeviceDescriptor
            if let iqDev = app.device, let uuid = iqDev.uuid?.uuidString {
                if let active = self.activeDescriptor, active.uuid.lowercased() == uuid.lowercased() {
                    resolved = active
                } else {
                    resolved = GarminDeviceDescriptor(
                        uuid: uuid,
                        friendlyName: iqDev.friendlyName,
                        modelName: iqDev.modelName,
                        partNumber: iqDev.partNumber
                    )
                }
            } else {
                resolved = self.activeDescriptor ?? GarminDeviceDescriptor(uuid: "unknown")
            }

            let normalized = resolved.uuid.lowercased()
            let matchesRegistered = self.registeredDeviceUUID == nil || self.registeredDeviceUUID == normalized
            var promoted = false
            if matchesRegistered,
               normalized != "unknown",
               self.characteristicsReadyUUID != normalized || self.currentConnectionStatus != .ready
            {
                // After a background BLE disconnect/reconnect, ConnectIQ 1.8.0 can deliver live
                // GATT indications without re-firing `deviceCharacteristicsDiscovered(_:)`.
                // Receiving a valid watch message proves the GATT link is open, so promote to
                // `.ready` so outbound ACKs and the CIQQA-4834 stall watchdog are never suppressed.
                self.characteristicsReadyUUID = normalized
                self.currentConnectionStatus = .ready
                promoted = true
            }
            return (resolved, promoted)
        }()

        if promotedToReady {
            garminAdapterLog.notice("Garmin promoting connection to ready on live message uuid=\(descriptor.uuid, privacy: .public)")
            self.emit(.bluetoothStateChanged(self.bluetoothState))
            self.emit(.connectionStatusChanged(deviceUUID: descriptor.uuid, status: .ready))
        }

        self.emit(.messageReceived(device: descriptor, rawData: rawData))
    }

    // MARK: - Internals

    private func ensureInitialized() -> ConnectIQ? {
        self.lock.lock()
        let already = self.isInitialized
        self.lock.unlock()

        guard let sdk = ConnectIQ.sharedInstance() else { return nil }
        if !already {
            sdk.initialize(
                withUrlScheme: Self.urlScheme,
                uiOverrideDelegate: self,
                stateRestorationIdentifier: Self.stateRestorationIdentifier
            )
            self.lock.lock()
            self.isInitialized = true
            self.lock.unlock()
            garminAdapterLog.notice("initialized ConnectIQ SDK lazily with scheme=\(Self.urlScheme, privacy: .public)")
        }
        return sdk
    }

    private func resolveIQDevice(for descriptor: GarminDeviceDescriptor) -> IQDevice? {
        if let archived = descriptor.archivedDeviceData,
           let unarchived = try? NSKeyedUnarchiver.unarchivedObject(ofClass: IQDevice.self, from: archived)
        {
            return unarchived
        }
        guard let uuid = UUID(uuidString: descriptor.uuid) else { return nil }
        let model = descriptor.modelName ?? ""
        let friendly = descriptor.friendlyName ?? descriptor.modelName ?? "Garmin watch"
        if let part = descriptor.partNumber, !part.isEmpty {
            return IQDevice(id: uuid, modelName: model, friendlyName: friendly, partNumber: part)
        }
        return IQDevice(id: uuid, modelName: model, friendlyName: friendly)
    }

    private func makeIQApp(for device: IQDevice) -> IQApp? {
        guard let appUUID = UUID(uuidString: GarminSlv3Protocol.solstoneGarminAppID),
              let storeUUID = UUID(uuidString: GarminSlv3Protocol.solstoneGarminStoreID)
        else {
            return nil
        }
        return IQApp(uuid: appUUID, store: storeUUID, device: device)
    }

    private func mapDeviceStatus(_ status: IQDeviceStatus, uuid: String) -> GarminConnectionStatus {
        switch status {
        case .invalidDevice:
            return .invalidDevice
        case .bluetoothNotReady:
            return .bluetoothNotReady
        case .notFound:
            return .notFound
        case .notConnected:
            return .notConnected
        case .connected:
            self.lock.lock()
            let ready = self.characteristicsReadyUUID == uuid
            self.lock.unlock()
            return ready ? .ready : .connectedAwaitingCharacteristics
        @unknown default:
            return .notConnected
        }
    }

    private func emit(_ event: GarminTransportEvent) {
        self.lock.lock()
        let handler = self.eventHandler
        self.lock.unlock()
        handler?(event)
    }
}
