// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import SolstoneMobile
import UIKit
import os

nonisolated private let garminLog = Logger(subsystem: "app.solstone.swift", category: "garmin")

/// Coordinates Garmin watch setup, BLE message reception, crash-safe SLV3 slab spooling,
/// half-duplex cumulative ACKs, and CIQQA-4834 stall detection.
///
/// Privacy & non-interference invariants:
/// - Zero Garmin SDK calls occur until the owner explicitly activates Garmin watch setup or
///   a persisted Garmin device record already exists on disk.
/// - All persisted watch data carries no journal identity, so held audio drains to whichever
///   journal is paired and confirmed.
/// - Outbound ACKs are strictly serialized (at most one in-flight `sendMessage` at a time),
///   gated on `.ready` (`connected` + `deviceCharacteristicsDiscovered`), and guarded by a
///   watchdog to surface Garmin's iOS SDK `CIQQA-4834` send stall without losing inbound audio.
@MainActor
@Observable
final class GarminWatchManager {
    typealias BackgroundTaskStarter = @MainActor @Sendable (String, @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    typealias BackgroundTaskEnder = @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void

    static let defaultAckWatchdogSeconds: TimeInterval = 30.0

    private let contactStore: GarminWatchContactStore
    private let spool: GarminSlabSpool
    private let transport: any GarminTransportAdapting
    private let kickTransferEngine: @Sendable () async -> Void
    private let ackWatchdogSeconds: TimeInterval
    private let bgDoorbellDelaySeconds: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private let startBackgroundTask: BackgroundTaskStarter
    private let endBackgroundTask: BackgroundTaskEnder
    private let openExternalURL: @MainActor (URL) -> Void
    private let isAgeGateClosed: @MainActor () -> Bool
    private let glow: GarminGlowCourier?

    private(set) var contact: GarminWatchContactRecord
    private(set) var isConnectMobileInstalled: Bool
    private(set) var bluetoothState: GarminBluetoothState
    private(set) var connectionStatus: GarminConnectionStatus
    private(set) var watchAppStatus: GarminInstalledAppStatus
    private(set) var isLinkStalled: Bool = false
    private(set) var isRetryingStalledLink: Bool = false
    /// What is kept of the watch's glows and isn't on its way.
    private(set) var keptGlow: GarminGlowSpool.Kept
    var showsTwoWatchesUnsupportedNotice: Bool = false
    var pendingOpenWatchPage: Bool = false

    @ObservationIgnored private var ackInFlight: Bool = false
    @ObservationIgnored private var inFlightSlabCount: Int = 0
    @ObservationIgnored private var sawDisconnectWhileStalled: Bool = false
    @ObservationIgnored private var ackGeneration: UInt64 = 0
    @ObservationIgnored private var lastSentAckSeq: Int64 = -1
    @ObservationIgnored private var queuedAck: (device: GarminDeviceDescriptor, ackSeq: Int64, isBgOrigin: Bool)?
    @ObservationIgnored private var doorbellTask: Task<Void, Never>?
    @ObservationIgnored private var ackWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRxTask: Task<Void, Never>?
    @ObservationIgnored private var activeBackgroundTasks: [UIBackgroundTaskIdentifier] = []

    var isActivated: Bool {
        self.contact.isActivated
    }

    init(
        contactStore: GarminWatchContactStore = GarminWatchContactStore(),
        spool: GarminSlabSpool,
        transport: any GarminTransportAdapting,
        kickTransferEngine: @escaping @Sendable () async -> Void = {},
        ackWatchdogSeconds: TimeInterval = GarminWatchManager.defaultAckWatchdogSeconds,
        bgDoorbellDelaySeconds: TimeInterval = GarminSlv3Protocol.bgDoorbellDelaySeconds,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        startBackgroundTask: @escaping BackgroundTaskStarter = { name, onExpire in
            UIApplication.shared.beginBackgroundTask(withName: name) {
                Task { @MainActor in onExpire() }
            }
        },
        endBackgroundTask: @escaping BackgroundTaskEnder = { identifier in
            if identifier != .invalid {
                UIApplication.shared.endBackgroundTask(identifier)
            }
        },
        openExternalURL: @escaping @MainActor (URL) -> Void = { url in
            UIApplication.shared.open(url)
        },
        isAgeGateClosed: @escaping @MainActor () -> Bool = { false },
        glow: GarminGlowCourier? = nil
    ) {
        self.contactStore = contactStore
        self.spool = spool
        self.transport = transport
        self.kickTransferEngine = kickTransferEngine
        self.ackWatchdogSeconds = ackWatchdogSeconds
        self.bgDoorbellDelaySeconds = bgDoorbellDelaySeconds
        self.nowProvider = nowProvider
        self.startBackgroundTask = startBackgroundTask
        self.endBackgroundTask = endBackgroundTask
        self.openExternalURL = openExternalURL
        self.isAgeGateClosed = isAgeGateClosed
        self.glow = glow
        self.keptGlow = GarminGlowSpool.Kept(isUnread: glow?.spool.mayKeepSomething == true)

        let loaded = contactStore.load()
        self.contact = loaded
        self.isConnectMobileInstalled = loaded.isActivated ? transport.isConnectMobileInstalled : true
        self.bluetoothState = loaded.isActivated ? transport.bluetoothState : .unknown
        self.connectionStatus = loaded.isActivated ? transport.connectionStatus : .unlinked
        self.watchAppStatus = loaded.isActivated ? transport.watchAppStatus : .unknown

        self.transport.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleTransportEvent(event)
            }
        }
    }

    /// Launch restoration entry point. Strictly no-op with zero SDK calls unless a Garmin watch
    /// was already linked by the owner. Safe to invoke synchronously during app launch so
    /// CoreBluetooth state restoration attaches immediately.
    func restoreIfActivated() {
        guard !self.isAgeGateClosed(), self.contact.isActivated else { return }
        self.refreshTransportSnapshot()
        if let device = self.contact.device {
            self.transport.restoreIfSavedDevice(device)
        }
    }

    /// Handles an explicit owner tap of `https://go.solstone.app/garmin`. Ignored while the
    /// transport cannot link a watch, so the link changes nothing an owner can see.
    func handleActivationLink(appleWatchPaired: Bool) {
        guard self.transport.canLinkWatch, !self.isAgeGateClosed() else { return }
        if appleWatchPaired {
            self.showsTwoWatchesUnsupportedNotice = true
            return
        }
        self.contact = self.contactStore.update { record in
            record.isActivated = true
        }
        var hidden = UserSettings.hiddenHomeSourceIDs
        if hidden.remove("watch") != nil {
            UserSettings.hiddenHomeSourceIDs = hidden
        }
        self.pendingOpenWatchPage = true
        self.refreshTransportSnapshot()
        if let existing = self.contact.device {
            self.transport.registerDevice(existing)
            self.transport.refreshAppStatus(for: existing)
        } else {
            self.requestDeviceSelection()
        }
    }

    /// Handles the local `solstone://?...` return URL from Garmin Connect Mobile device selection.
    /// Ignored while the transport cannot link a watch.
    func handleDeviceSelectionCallback(_ url: URL, appleWatchPaired: Bool) {
        guard self.transport.canLinkWatch, !self.isAgeGateClosed(), !appleWatchPaired else { return }
        self.contact = self.contactStore.update { record in
            record.isActivated = true
        }
        self.pendingOpenWatchPage = true
        guard let selected = self.transport.parseDeviceSelectionCallback(url) else {
            self.refreshTransportSnapshot()
            return
        }
        self.contact = self.contactStore.update { record in
            record.isActivated = true
            record.device = selected
        }
        self.ackWatchdogTask?.cancel()
        self.ackWatchdogTask = nil
        self.doorbellTask?.cancel()
        self.doorbellTask = nil
        self.ackGeneration &+= 1
        self.ackInFlight = false
        self.queuedAck = nil
        self.glow?.release()
        self.lastSentAckSeq = -1
        self.isLinkStalled = false
        self.isRetryingStalledLink = false
        self.sawDisconnectWhileStalled = false
        self.transport.registerDevice(selected)
        self.transport.refreshAppStatus(for: selected)
        self.refreshTransportSnapshot()
        garminLog.notice("garmin device selected uuid=\(selected.uuid, privacy: .public)")
    }

    func requestDeviceSelection() {
        guard !self.isAgeGateClosed() else { return }
        self.refreshTransportSnapshot()
        self.transport.requestDeviceSelection()
    }

    func openAppStoreForConnectMobile() {
        self.transport.openAppStoreForConnectMobile()
    }

    func openConnectIQStore() {
        guard let device = self.contact.device else {
            self.requestDeviceSelection()
            return
        }
        self.transport.openConnectIQStore(for: device)
    }

    func openBluetoothSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        self.openExternalURL(url)
    }

    func refreshStatusIfActivated() {
        guard self.contact.isActivated else { return }
        self.refreshTransportSnapshot()
        if let device = self.contact.device, self.connectionStatus == .ready {
            self.transport.refreshAppStatus(for: device)
        }
    }

    /// Re-registers the Connect IQ device channel and sends a fresh probe ACK with a new generation
    /// token so a wedged prior send cannot interfere with recovery. If the probe times out again,
    /// `isLinkStalled` returns to `true`.
    func retryStalledLink() {
        guard !self.isAgeGateClosed(), let device = self.contact.device else { return }
        self.ackWatchdogTask?.cancel()
        self.ackWatchdogTask = nil
        self.doorbellTask?.cancel()
        self.doorbellTask = nil
        self.ackGeneration &+= 1
        let retryGeneration = self.ackGeneration
        self.ackInFlight = false
        self.isLinkStalled = false
        self.isRetryingStalledLink = true
        self.sawDisconnectWhileStalled = false
        self.transport.reconnectDevice(device)
        self.refreshTransportSnapshot()
        if Self.isDisconnectedStatus(self.connectionStatus) {
            self.sawDisconnectWhileStalled = true
        }
        self.queuedAck = (device: device, ackSeq: self.lastSentAckSeq, isBgOrigin: false)
        if self.connectionStatus == .ready && self.inFlightSlabCount == 0 {
            self.flushQueuedAckIfPossible()
        } else {
            let watchdogDelay = self.ackWatchdogSeconds
            self.ackWatchdogTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(watchdogDelay))
                guard !Task.isCancelled, let self, self.ackGeneration == retryGeneration, !self.ackInFlight else { return }
                self.isLinkStalled = true
                self.isRetryingStalledLink = false
                self.sawDisconnectWhileStalled = self.sawDisconnectWhileStalled || Self.isDisconnectedStatus(self.connectionStatus)
                self.queuedAck = nil
                garminLog.error("garmin reconnect retry watchdog expired before link became ready; marking link stalled")
            }
        }
    }

    func consumePendingWatchPageOpen() -> Bool {
        guard self.pendingOpenWatchPage else { return false }
        self.pendingOpenWatchPage = false
        return true
    }

    /// Processes an incoming binary payload from the watch (`SLV3` audio slab or `SLVS` status frame)
    /// strictly in FIFO arrival order.
    func handleIncomingPayload(device: GarminDeviceDescriptor, rawData: Data) {
        let isSlv3 = GarminSlv3Protocol.isSlv3(rawData)
        if isSlv3 {
            self.inFlightSlabCount += 1
        }
        let previous = self.pendingRxTask
        self.pendingRxTask = Task { @MainActor [weak self] in
            await previous?.value
            await self?.processIncomingPayload(device: device, rawData: rawData, alreadyCountedSlab: isSlv3)
        }
    }

    func processIncomingPayload(device: GarminDeviceDescriptor, rawData: Data) async {
        await self.processIncomingPayload(device: device, rawData: rawData, alreadyCountedSlab: false)
    }

    private func processIncomingPayload(
        device: GarminDeviceDescriptor,
        rawData: Data,
        alreadyCountedSlab: Bool
    ) async {
        var holdingSlabSlot = alreadyCountedSlab
        var invokedEnqueueAck = false
        defer {
            if holdingSlabSlot {
                self.inFlightSlabCount = max(0, self.inFlightSlabCount - 1)
                holdingSlabSlot = false
            }
            if !invokedEnqueueAck, !self.isAgeGateClosed(), self.inFlightSlabCount == 0, self.doorbellTask == nil,
               self.queuedAck != nil || self.glow?.isDue == true {
                self.flushQueuedAckIfPossible()
            }
        }

        guard !self.isAgeGateClosed() else { return }

        let bgTaskID = self.beginBoundedBackgroundTask(named: "solstone.garmin.rx")
        let now = self.nowProvider()

        if GarminSlv3Protocol.isSlvs(rawData) {
            guard let status = GarminSlv3Protocol.parseSlvs(rawData) else {
                self.finishBackgroundTask(bgTaskID)
                return
            }
            garminLog.notice("garmin SLVS bat=\(status.batPct) seg=\(status.segId) freeKb=\(status.freeKb) writeMaxMs=\(status.writeMaxMs) dropped=\(status.droppedChunks) bgWakes=\(status.bgWakeCount) resets=\(status.resetCount) txErrs=\(status.txErrs) pending=\(status.pendingSlabs) flags=\(status.statusFlags) end=\(status.lastEndReason)")
            self.contact = self.contactStore.update { record in
                record.isActivated = true
                if record.device == nil || record.device?.uuid.lowercased() == device.uuid.lowercased() {
                    record.device = record.device ?? device
                }
                record.lastContactAt = now
                record.watchProtoVersion = status.protoVer
                record.waitingSlabs = status.pendingSlabs
                record.storageFull = status.storageFull
                record.lastEndReason = status.lastEndReason
            }
            self.promoteReadyOnLiveInboundMessage()
            if status.pendingSlabs == 0 {
                // Idle channel hello: confirms version and supplies sun-arc tzdb coordinates.
                invokedEnqueueAck = true
                self.enqueueAck(device: device, ackSeq: -1, isBgOrigin: false, bgTaskID: bgTaskID)
            } else {
                self.finishBackgroundTask(bgTaskID)
            }
            return
        }

        if GarminGlowInbox.isGlow(rawData) {
            await self.receiveGlow(device: device, rawData: rawData, now: now, bgTaskID: bgTaskID)
            return
        }

        guard GarminSlv3Protocol.isSlv3(rawData) else {
            self.finishBackgroundTask(bgTaskID)
            return
        }

        if !holdingSlabSlot {
            self.inFlightSlabCount += 1
            holdingSlabSlot = true
        }
        let action = await self.spool.onSlab(deviceKey: device.uuid, rawSlab: rawData)
        self.inFlightSlabCount = max(0, self.inFlightSlabCount - 1)
        holdingSlabSlot = false

        let isMalformedFrame = action.rejectedReason == "not_slv3"
            || action.rejectedReason == "tag_mismatch"
            || action.rejectedReason == "version_mismatch"
        if !isMalformedFrame {
            self.lastSentAckSeq = min(self.lastSentAckSeq, action.ackSeq)
            if let queued = self.queuedAck, queued.ackSeq > action.ackSeq {
                if self.glow?.isDue != true { // its answer waits for the same timer
                    self.doorbellTask?.cancel()
                    self.doorbellTask = nil
                }
                self.queuedAck = nil
                if self.isRetryingStalledLink && !self.ackInFlight {
                    self.ackWatchdogTask?.cancel()
                    self.ackWatchdogTask = nil
                    self.isRetryingStalledLink = false
                }
            }
        }

        if action.segmentsCommitted > 0 {
            garminLog.notice("garmin committed segments=\(action.segmentsCommitted) ackSeq=\(action.ackSeq)")
            let kick = self.kickTransferEngine
            Task {
                await kick()
            }
        }

        if action.rejectedReason == "version_mismatch", action.watchProtoVer >= 0 {
            self.contact = self.contactStore.update { record in
                record.isActivated = true
                record.device = record.device ?? device
                record.lastContactAt = now
                record.watchProtoVersion = action.watchProtoVer
            }
            self.finishBackgroundTask(bgTaskID)
            return
        }
        if let rejectedReason = action.rejectedReason {
            garminLog.warning("garmin slab rejected reason=\(rejectedReason, privacy: .public)")
            self.finishBackgroundTask(bgTaskID)
            return
        }
        if action.heldWithoutStart {
            garminLog.notice("garmin slab held without a start")
        }

        self.contact = self.contactStore.update { record in
            record.isActivated = true
            record.device = record.device ?? device
            record.lastContactAt = now
            if action.segmentsCommitted > 0, record.firstReceiptAt == nil {
                record.firstReceiptAt = now
            }
            record.watchProtoVersion = action.watchProtoVer
            if action.queueDrained {
                record.waitingSlabs = 0
                record.storageFull = false
            }
        }

        self.promoteReadyOnLiveInboundMessage()

        if action.shouldAck, action.ackSeq >= 0 {
            invokedEnqueueAck = true
            self.enqueueAck(device: device, ackSeq: action.ackSeq, isBgOrigin: action.isBgOrigin, bgTaskID: bgTaskID)
        } else {
            self.finishBackgroundTask(bgTaskID)
        }
    }

    // MARK: - Glow

    private func receiveGlow(
        device: GarminDeviceDescriptor,
        rawData: Data,
        now: Date,
        bgTaskID: UIBackgroundTaskIdentifier
    ) async {
        guard let glow = self.glow, let heard = await glow.spool.receive(rawData) else {
            self.finishBackgroundTask(bgTaskID)
            return
        }
        // A burst brings many messages, and each update writes a file.
        if !self.contact.isActivated || self.contact.device == nil
            || self.contact.lastContactAt.map({ abs(now.timeIntervalSince($0)) >= 10 }) ?? true {
            self.contact = self.contactStore.update { record in
                record.isActivated = true
                record.device = record.device ?? device
                record.lastContactAt = now
            }
        }
        self.promoteReadyOnLiveInboundMessage()
        if heard.took != .nothing {
            self.keptGlow = await glow.spool.kept()
        }
        if await glow.spool.isLeaveDue {
            Task { await self.leaveGlow() }
        } else if heard.took == .glow {
            Task { await self.handOnGlow { await $0.handOn() } }
        }
        guard !self.isLinkStalled else {
            self.finishBackgroundTask(bgTaskID)
            return
        }
        glow.owe(heard, rawData)
        if !heard.background {
            // The watch's app is open, so its background part has gone.
            self.doorbellTask?.cancel()
            self.doorbellTask = nil
            self.flushQueuedAckIfPossible(completingBackgroundTask: bgTaskID)
        } else if glow.isDue || self.queuedAck != nil {
            self.scheduleDoorbellFlush(bgTaskID: bgTaskID)
        } else {
            self.finishBackgroundTask(bgTaskID)
        }
    }

    /// Makes a glow of what is ready and hands on what waits. Safe to call whenever there may be something.
    func leaveGlow() async {
        await self.handOnGlow { await $0.leave() }
    }

    func deleteGlowPiece(_ piece: GarminGlowSpool.Piece) async {
        guard let glow = self.glow else { return }
        await glow.spool.delete(piece)
        self.keptGlow = await glow.spool.kept()
    }

    private func handOnGlow(_ work: (GarminGlowSpool) async -> Void) async {
        guard let glow = self.glow, !self.isAgeGateClosed() else { return }
        let bgTaskID = self.beginBoundedBackgroundTask(named: "solstone.garmin.glow")
        if self.keptGlow.isUnread { self.keptGlow = await glow.spool.kept() }
        await work(glow.spool)
        let kept = await glow.spool.kept()
        if self.keptGlow != kept { self.keptGlow = kept }
        self.finishBackgroundTask(bgTaskID)
    }

    /// An answer about glows goes through the same slot as one about recordings, which go first.
    private func flushGlowAnswer(completingBackgroundTask bgTaskID: UIBackgroundTaskIdentifier) {
        guard let glow = self.glow, glow.isDue, let device = self.contact.device else {
            self.finishBackgroundTask(bgTaskID)
            return
        }
        self.ackInFlight = true
        self.ackGeneration &+= 1
        let generation = self.ackGeneration
        Task { @MainActor [weak self] in
            let answer = await glow.takeAnswer()
            guard let self else { return }
            guard self.ackGeneration == generation else {
                self.finishBackgroundTask(bgTaskID)
                return
            }
            self.send(answer, to: device, generation: generation, completingBackgroundTask: bgTaskID)
        }
    }

    private static func isDisconnectedStatus(_ status: GarminConnectionStatus) -> Bool {
        switch status {
        case .unlinked, .invalidDevice, .notFound, .bluetoothNotReady, .notConnected:
            true
        case .connectedAwaitingCharacteristics, .ready:
            false
        }
    }

    private func handleTransportEvent(_ event: GarminTransportEvent) {
        switch event {
        case .connectMobileMissing:
            self.isConnectMobileInstalled = false
        case .bluetoothStateChanged(let state):
            self.bluetoothState = state
        case .connectionStatusChanged(_, let status):
            self.connectionStatus = status
            switch status {
            case .unlinked, .invalidDevice, .notFound, .bluetoothNotReady, .notConnected:
                if self.isLinkStalled || self.isRetryingStalledLink {
                    self.sawDisconnectWhileStalled = true
                }
            case .connectedAwaitingCharacteristics:
                break
            case .ready:
                if self.isLinkStalled && self.sawDisconnectWhileStalled {
                    self.isLinkStalled = false
                    self.sawDisconnectWhileStalled = false
                } else if self.isRetryingStalledLink {
                    // The retry probe now runs on a fresh `.ready` link; any earlier disconnect was consumed.
                    self.sawDisconnectWhileStalled = false
                }
                if let device = self.contact.device {
                    self.transport.refreshAppStatus(for: device)
                }
                self.flushQueuedAckIfPossible()
            }
        case .appStatusChanged(_, let status):
            self.watchAppStatus = status
        case .messageReceived(let device, let rawData):
            self.handleIncomingPayload(device: device, rawData: rawData)
        }
    }

    private func promoteReadyOnLiveInboundMessage() {
        if self.connectionStatus != .ready {
            self.refreshTransportSnapshot()
        }
        if self.connectionStatus == .connectedAwaitingCharacteristics {
            self.connectionStatus = .ready
        }
    }

    private func refreshTransportSnapshot() {
        self.isConnectMobileInstalled = self.transport.isConnectMobileInstalled
        self.bluetoothState = self.transport.bluetoothState
        self.connectionStatus = self.transport.connectionStatus
        self.watchAppStatus = self.transport.watchAppStatus
    }

    private func enqueueAck(
        device: GarminDeviceDescriptor,
        ackSeq: Int64,
        isBgOrigin: Bool,
        bgTaskID: UIBackgroundTaskIdentifier
    ) {
        if self.isLinkStalled {
            // Do not pile more sends onto a wedged SDK queue; audio keeps landing deduped.
            self.finishBackgroundTask(bgTaskID)
            return
        }

        if let existing = self.queuedAck {
            let mergedSeq = ackSeq >= 0 ? ackSeq : existing.ackSeq
            let mergedBg = existing.isBgOrigin && isBgOrigin
            self.queuedAck = (device, mergedSeq, mergedBg)
        } else {
            self.queuedAck = (device, ackSeq, isBgOrigin)
        }

        if isBgOrigin {
            self.scheduleDoorbellFlush(bgTaskID: bgTaskID)
        } else {
            self.doorbellTask?.cancel()
            self.doorbellTask = nil
            self.flushQueuedAckIfPossible(completingBackgroundTask: bgTaskID)
        }
    }

    /// The watch's background part has to be gone before an answer can wake it. Both kinds of answer wait for this.
    private func scheduleDoorbellFlush(bgTaskID: UIBackgroundTaskIdentifier) {
        self.doorbellTask?.cancel()
        let delay = self.bgDoorbellDelaySeconds
        self.doorbellTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled, let self else {
                self?.finishBackgroundTask(bgTaskID)
                return
            }
            self.doorbellTask = nil
            self.flushQueuedAckIfPossible(completingBackgroundTask: bgTaskID)
        }
    }

    private func flushQueuedAckIfPossible(completingBackgroundTask bgTaskID: UIBackgroundTaskIdentifier = .invalid) {
        guard !self.isLinkStalled else {
            self.finishBackgroundTask(bgTaskID)
            return
        }
        guard !self.ackInFlight else {
            self.finishBackgroundTask(bgTaskID)
            return
        }
        guard self.inFlightSlabCount == 0 else {
            self.finishBackgroundTask(bgTaskID)
            return
        }
        guard self.connectionStatus == .ready else {
            self.finishBackgroundTask(bgTaskID)
            return
        }
        // While the watch's background part may still run, nothing goes. That timer ends in another flush.
        guard self.doorbellTask == nil else {
            self.finishBackgroundTask(bgTaskID)
            return
        }
        guard let next = self.queuedAck else {
            self.flushGlowAnswer(completingBackgroundTask: bgTaskID)
            return
        }

        self.queuedAck = nil
        self.ackInFlight = true
        self.lastSentAckSeq = next.ackSeq
        self.ackGeneration &+= 1
        let generation = self.ackGeneration

        let tzInfo = self.tzPointIfNeeded(forHello: next.ackSeq < 0)
        let payload = GarminSlv3Protocol.buildAckPayload(ackSeq: next.ackSeq, tzPointLatLon100: tzInfo.point)
        self.send(payload, to: next.device, generation: generation, completingBackgroundTask: bgTaskID) { [weak self] in
            guard let self, let tzKey = tzInfo.key else { return }
            self.contact = self.contactStore.update { record in
                record.lastAckTzKey = tzKey
            }
        }
    }

    private func send(
        _ payload: [String: Any],
        to device: GarminDeviceDescriptor,
        generation: UInt64,
        completingBackgroundTask bgTaskID: UIBackgroundTaskIdentifier,
        onSuccess: @escaping @MainActor () -> Void = {}
    ) {
        let watchdogDelay = self.ackWatchdogSeconds
        self.ackWatchdogTask?.cancel()
        self.ackWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(watchdogDelay))
            guard !Task.isCancelled, let self, self.ackInFlight, self.ackGeneration == generation else { return }
            self.isLinkStalled = true
            self.isRetryingStalledLink = false
            self.sawDisconnectWhileStalled = self.sawDisconnectWhileStalled || Self.isDisconnectedStatus(self.connectionStatus)
            self.ackInFlight = false
            self.queuedAck = nil
            self.glow?.release()
            garminLog.error("garmin outbound ACK watchdog expired; marking link stalled")
            self.finishBackgroundTask(bgTaskID)
        }

        self.transport.sendAck(payload, to: device) { [weak self] outcome in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.ackGeneration == generation else {
                    self.finishBackgroundTask(bgTaskID)
                    return
                }
                self.ackWatchdogTask?.cancel()
                self.ackWatchdogTask = nil
                self.ackInFlight = false
                switch outcome {
                case .success:
                    self.isLinkStalled = false
                    self.isRetryingStalledLink = false
                    self.sawDisconnectWhileStalled = false
                    onSuccess()
                case .failure(let reason):
                    garminLog.warning("garmin outbound ACK failed reason=\(reason, privacy: .public)")
                    if self.isRetryingStalledLink {
                        self.isRetryingStalledLink = false
                        self.isLinkStalled = true
                        self.sawDisconnectWhileStalled = self.sawDisconnectWhileStalled || Self.isDisconnectedStatus(self.connectionStatus)
                        self.queuedAck = nil
                    }
                }
                self.flushQueuedAckIfPossible(completingBackgroundTask: bgTaskID)
            }
        }
    }

    /// Sends `"z": [lat100, lon100]` on hello frames or whenever the local calendar day or timezone changed,
    /// keeping routine ACKs as small as possible (`{"a": seq, "v": 1}`).
    private func tzPointIfNeeded(forHello: Bool) -> (point: (Int, Int)?, key: String?) {
        let now = self.nowProvider()
        let zoneId = SunArcZonePoints.systemZoneId
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        let c = cal.dateComponents([.year, .month, .day], from: now)
        let key = String(format: "%04d%02d%02d|%@", c.year ?? 1970, c.month ?? 1, c.day ?? 1, zoneId)
        if forHello || self.contact.lastAckTzKey != key {
            return (GarminSlv3Protocol.systemTzPointLatLon100(zoneId: zoneId), key)
        }
        return (nil, nil)
    }

    private func beginBoundedBackgroundTask(named name: String) -> UIBackgroundTaskIdentifier {
        var boxID: UIBackgroundTaskIdentifier = .invalid
        let identifier = self.startBackgroundTask(name) { [weak self] in
            self?.finishBackgroundTask(boxID)
        }
        boxID = identifier
        if identifier != .invalid {
            self.activeBackgroundTasks.append(identifier)
        }
        return identifier
    }

    private func finishBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        guard identifier != .invalid else { return }
        if let idx = self.activeBackgroundTasks.firstIndex(of: identifier) {
            self.activeBackgroundTasks.remove(at: idx)
            self.endBackgroundTask(identifier)
        }
    }
}

extension GarminSlabSpool {
    /// What the shared code can't make a clip of is kept, so giving up loses nothing.
    nonisolated static let playableRest: @Sendable (Data) -> Rest? = { clip in
        do {
            guard let rest = try GarminRest(clip: clip) else { return nil }
            return Rest(
                skippedMs: rest.skippedMilliseconds, lengthMs: rest.lengthMilliseconds,
                leftOut: rest.leftOut, audio: rest.audio
            )
        } catch {
            garminLog.error("garmin rest failed: \(String(describing: type(of: error)), privacy: .public)")
            return nil
        }
    }

    nonisolated static let logSetAside: @Sendable () -> Void = { garminLog.notice("garmin sound set aside") }
}
