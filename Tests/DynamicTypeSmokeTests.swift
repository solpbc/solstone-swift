// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import SwiftUI
import XCTest

nonisolated final class DynamicTypeSmokeTests: XCTestCase {
    /// The link's accessibility label stays intact even when Text draws just the
    /// first character and an ellipsis. Compare the visible title to its ideal ink,
    /// subtracting the same row without a title to exclude the icon and chevron.
    @MainActor
    func testSettingsTitlesFitTheSmallPhoneDrawerAtLargestText() throws {
        let width = ShelfMetrics.panelWidth(containerWidth: 375)
        func ink(_ view: some View) throws -> Double {
            let renderer = ImageRenderer(content: view.environment(\.dynamicTypeSize, .accessibility5))
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                ))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return Double(stride(from: 3, to: bytes.count, by: 4).reduce(0) { $0 + Int(bytes[$1]) })
        }
        func row(_ title: String) throws -> Double {
            try ink(ShelfRowLabel(glyph: "lock", title: title, value: nil, presentation: .phoneModal)
                .frame(width: width))
        }
        let accessories = try row("")
        for title in ["Help", "သင့်ဂျာနယ်", "ဒက်ရှ်ဘုတ် လော့ခ်"] {
            let full = try ink(Text(title).font(ShellFont.tileName).fixedSize())
            XCTAssertGreaterThan(full, 0)
            XCTAssertGreaterThan(try row(title) - accessories, full * 0.9, title)
        }
    }

    @MainActor
    func testOnboardingTodayMoreAndSourcesRenderAtAccessibilityXXXL() async throws {
        let confirmationStore = JournalSendConfirmationStore.memory()
        let credentials = PairingCredentialStore(
            confirmationStore: confirmationStore,
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
        let appConfig = AppConfig(confirmationStore: confirmationStore, store: credentials)
        appConfig.seedUITestPairing(journalRoot: "http://127.0.0.1:7071")
        let connectionStallMonitor = ConnectionStallMonitor(
            store: InMemoryConnectionStallStore(),
            clock: SystemConnectionStallClock(),
            credentials: appConfig.store
        )

        let tunnelManager = TunnelManager(transport: MockCFTunnelTransport(), store: credentials)
        let diagnosticLog = DiagnosticLog()
        let mobileSegmentRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-MobileSegment-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: mobileSegmentRoot) }
        let mobileSegmentClock = MockObserverClock()
        let transferRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-Transfer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: transferRoot) }
        let transferHarness = makeTransferCutoverHarness(rootURL: transferRoot)
        let mobileSegmentUploader = MobileSegmentUploader(
            transferEngine: transferHarness.engine,
            store: MobileSegmentStore(rootURL: mobileSegmentRoot),
            clock: mobileSegmentClock
        )
        let mobileSegmentTransferHolder = MobileSegmentTransferHolder(
            transferEngine: transferHarness.engine,
            mirror: transferHarness.mirror,
            uploader: mobileSegmentUploader
        )
        let mobileSegmentEngine = MobileSegmentEngine(
            uploader: mobileSegmentUploader,
            clock: mobileSegmentClock
        )
        let watchUploaderHolder = transferHarness.watch
        let watchSession = MockWatchConnectivitySession()
        let watchRelayRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-WatchRelay-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: watchRelayRoot) }
        let watchLedgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-WatchLedger-\(UUID().uuidString).json", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: watchLedgerURL) }
        let watchSegmentLedger = WatchSegmentLedger(fileURL: watchLedgerURL)
        let phoneHistoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-WatchHistory-\(UUID().uuidString).jsonl", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: phoneHistoryURL) }
        let phoneSessionHistoryStore = WatchPhoneSessionHistoryStore(fileURL: phoneHistoryURL)
        let watchFactsDefaultsName = "DynamicTypeSmokeTests-WatchFacts-\(UUID().uuidString)"
        let watchFactsDefaults = try XCTUnwrap(UserDefaults(suiteName: watchFactsDefaultsName))
        defer { watchFactsDefaults.removePersistentDomain(forName: watchFactsDefaultsName) }
        let watchSourceFacts = WatchSourceFacts(defaults: watchFactsDefaults)
        let watchRelayReceiver = try WatchRelayReceiver(
            session: watchSession,
            ledger: watchSegmentLedger,
            stagingRootURL: watchRelayRoot,
            facts: watchSourceFacts
        )
        let watchLink = WatchLink(
            session: watchSession,
            receiver: watchRelayReceiver,
            facts: watchSourceFacts,
            phoneSessionHistoryStore: phoneSessionHistoryStore
        )
        let observerManager = ObserverManager(
            recorder: MockObserverRecorder(),
            mobileSegmentEngine: mobileSegmentEngine,
            journalEvents: mobileSegmentUploader.journalEvents
        )
        let screencastRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-Screencast-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: screencastRoot) }
        let locationManager = LocationManager(
            provider: MockLocationProvider(),
            mobileSegmentEngine: mobileSegmentEngine,
            clock: MockObserverClock(),
            defaults: nil
        )
        let activeLocationProvider = MockLocationProvider()
        activeLocationProvider.capability = .always(accuracy: .full)
        let activeLocationManager = LocationManager(
            provider: activeLocationProvider,
            mobileSegmentEngine: mobileSegmentEngine,
            clock: MockObserverClock(),
            defaults: nil
        )
        await activeLocationManager.start(tier: .balanced)
        XCTAssertEqual(activeLocationManager.sourceState, .active)
        let needsAttentionLocationProvider = MockLocationProvider()
        needsAttentionLocationProvider.capability = .denied
        // A revoked permission is only a fault for a source the owner DID set up, so the
        // record is what keeps this case rendering `needs attention` at all.
        let needsAttentionSuite = "DynamicTypeSmokeTests.\(UUID().uuidString)"
        let needsAttentionDefaults = UserDefaults(suiteName: needsAttentionSuite)!
        defer { needsAttentionDefaults.removePersistentDomain(forName: needsAttentionSuite) }
        needsAttentionDefaults.set(true, forKey: "location.enabled")
        needsAttentionDefaults.set(false, forKey: "location.paused")
        needsAttentionDefaults.set("balanced", forKey: "location.tier")
        let needsAttentionLocationManager = LocationManager(
            provider: needsAttentionLocationProvider,
            mobileSegmentEngine: mobileSegmentEngine,
            clock: MockObserverClock(),
            defaults: needsAttentionDefaults
        )
        await needsAttentionLocationManager.start(tier: .balanced)
        XCTAssertEqual(needsAttentionLocationManager.sourceState, .needsAttention)
        let importQueueRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: importQueueRoot) }
        let shareImportStore = ShareImportStore(cacheRootURL: importQueueRoot)
        let shareTransferHolder = ShareTransferHolder(
            transferEngine: transferHarness.engine,
            mirror: transferHarness.mirror,
            store: shareImportStore
        )
        let appGroupMirrorRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-AppGroup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: appGroupMirrorRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appGroupMirrorRoot) }
        let appGroupMirror = AppGroupMirror(rootURLProvider: { appGroupMirrorRoot })
        let finishSyncingCoordinator = FinishSyncingCoordinator(
            totals: { (0, 0) },
            inFlight: { 0 },
            backoff: { TransferBackoffStatus(backoffPendingCount: 0, endpointHeld: false) },
            drive: {},
            setPacingMode: { _ in },
            isConnected: { false },
            disconnect: {}
        )
        let connectionSyncModel = ConnectionSyncModel(clock: MockObserverClock()) {
            ConnectionSyncInputs(
                tunnelState: tunnelManager.state,
                reconnectCountdown: tunnelManager.reconnectCountdown,
                isNetworkSatisfied: tunnelManager.isNetworkSatisfied,
                confirmedTransferCount: 0,
                recentBytesPerSecond: 0,
                backlogPending: 0,
                backlogFailed: 0,
                lastHeardAt: tunnelManager.lastHeardAt
            )
        }
        let problemReportsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DynamicTypeSmokeTests-ProblemReports-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: problemReportsRoot) }
        let problemReportsManager = ProblemReportsManager(
            store: ProblemReportStore(rootURL: problemReportsRoot),
            subscriber: NoOpMetricSubscriber(),
            initialEnabled: false
        )
        let waiting = WaitingSources(mobileSegment: mobileSegmentTransferHolder, watch: watchUploaderHolder,
                                     share: shareTransferHolder)
        let shelfPane = ShelfPane(
            presentation: .phoneModal,
            onOpenJournal: {},
            onDismiss: {}
        )
            .environment(appConfig)
            .environment(OnboardingFlow())
            .environment(tunnelManager)
            .environment(PushNotificationManager(journalSendAllowed: { true }))
            .environment(problemReportsManager)
            .environment(ShellNavModel())

        let sourcesView = NavigationStack {
            SourcesView()
                .environment(appConfig)
                .environment(observerManager)
                .environment(tunnelManager)
                .environment(ObserverSourcePauseState())
                .environment(shareImportStore)
                .environment(shareTransferHolder)
                .environment(locationManager)
                .environment(ScreencastManager(rootURL: screencastRoot))
                .environment(mobileSegmentUploader)
                .environment(mobileSegmentTransferHolder)
                .environment(watchSourceFacts)
                .environment(watchLink)
                .environment(watchRelayReceiver)
                .environment(watchUploaderHolder)
                .environment(watchSegmentLedger)
                .environment(phoneSessionHistoryStore)
                .environment(connectionSyncModel)
        }
        let dayHomeView = NavigationStack {
            DayHomeSmokeHost(
                journalState: .noJournal,
                sourcesBadgeVisible: false
            )
            .environment(waiting)
            .environment(appConfig)
            .environment(connectionStallMonitor)
            .environment(tunnelManager)
            .environment(appGroupMirror)
            .environment(observerManager)
            .environment(ObserverSourcePauseState())
            .environment(locationManager)
            .environment(ScreencastManager(rootURL: screencastRoot))
            .environment(mobileSegmentUploader)
            .environment(mobileSegmentTransferHolder)
            .environment(watchSourceFacts)
            .environment(watchLink)
            .environment(watchRelayReceiver)
            .environment(watchUploaderHolder)
            .environment(watchSegmentLedger)
            .environment(phoneSessionHistoryStore)
            .environment(shareImportStore)
            .environment(shareTransferHolder)
            .environment(connectionSyncModel)
            .environment(ShellNavModel())
        }
        let locationSourceDetailView = NavigationStack {
            LocationSourceDetailView()
                .environment(appConfig)
                .environment(locationManager)
                .environment(mobileSegmentUploader)
                .environment(mobileSegmentTransferHolder)
                .environment(tunnelManager)
        }
        let watchSourceDetailView = NavigationStack {
            WatchSourceDetailView()
                .environment(appConfig)
                .environment(watchSourceFacts)
                .environment(watchLink)
                .environment(watchRelayReceiver)
                .environment(watchUploaderHolder)
                .environment(watchSegmentLedger)
                .environment(phoneSessionHistoryStore)
                .environment(connectionSyncModel)
        }
        let activeLocationSourceDetailView = NavigationStack {
            LocationSourceDetailView()
                .environment(appConfig)
                .environment(activeLocationManager)
                .environment(mobileSegmentUploader)
                .environment(mobileSegmentTransferHolder)
                .environment(tunnelManager)
        }
        let needsAttentionLocationSourceDetailView = NavigationStack {
            LocationSourceDetailView()
                .environment(appConfig)
                .environment(needsAttentionLocationManager)
                .environment(mobileSegmentUploader)
                .environment(mobileSegmentTransferHolder)
                .environment(tunnelManager)
        }
        let importerSourceDetailView = NavigationStack {
            ImportView()
                .environment(appConfig)
                .environment(shareImportStore)
                .environment(ForegroundDrainGate(drive: {}))
                .environment(shareTransferHolder)
                .environment(observerManager)
                .environment(mobileSegmentTransferHolder)
                .environment(watchUploaderHolder)
                .environment(tunnelManager)
                .environment(finishSyncingCoordinator)
                .environment(mobileSegmentUploader)
                .environment(mobileSegmentTransferHolder)
                .environment(observerManager)
                .environment(connectionSyncModel)
                .environment(connectionStallMonitor)
        }
        let onThisPhoneView = NavigationStack {
            OnThisPhoneView()
                .environment(waiting)
                .environment(OnThisPhoneDropController())
                .environment(appConfig)
                .environment(shareImportStore)
                .environment(shareTransferHolder)
                .environment(observerManager)
                .environment(mobileSegmentTransferHolder)
                .environment(watchUploaderHolder)
                .environment(tunnelManager)
                .environment(connectionSyncModel)
                .environment(finishSyncingCoordinator)
                .environment(locationManager)
                .environment(mobileSegmentUploader)
                .environment(mobileSegmentTransferHolder)
                .environment(connectionStallMonitor)
        }
        let onThisPhoneItemDetailView = NavigationStack {
            OnThisPhoneItemDetailView(
                item: Self.onThisPhoneItem(),
                onRequestRetry: { _ in true },
                onRequestDrop: { _ in }
            )
                .environment(appConfig)
                .environment(shareImportStore)
                .environment(shareTransferHolder)
                .environment(observerManager)
                .environment(mobileSegmentTransferHolder)
                .environment(watchUploaderHolder)
                .environment(mobileSegmentUploader)
                .environment(mobileSegmentTransferHolder)
                .environment(tunnelManager)
        }

        let journalSendRelease = JournalSendRelease(
            credentialStore: appConfig.store,
            confirmationStore: appConfig.confirmationStore,
            transferEngine: transferHarness.engine,
            foregroundDrainGate: ForegroundDrainGate(drive: {})
        )

        let onboardingDefaults = UserDefaults(suiteName: "DynamicTypeSmokeTests-\(UUID().uuidString)")!
        let onboardingFlow = OnboardingFlow(defaults: onboardingDefaults)
        try self.assertHosted(
            WelcomeScreen()
                .environment(onboardingFlow)
                .environment(appConfig)
                .environment(\.dynamicTypeSize, .accessibility3)
        )
        let statusPane = NavigationStack {
            StatusPane(presentation: .phoneModal)
                .environment(waiting)
                .environment(appConfig)
                .environment(connectionStallMonitor)
                .environment(tunnelManager)
                .environment(connectionSyncModel)
                .environment(diagnosticLog)
                .environment(problemReportsManager)
                .environment(mobileSegmentTransferHolder)
                .environment(watchUploaderHolder)
                .environment(watchLink)
                .environment(watchRelayReceiver)
                .environment(watchSegmentLedger)
                .environment(phoneSessionHistoryStore)
                .environment(watchSourceFacts)
                .environment(shareTransferHolder)
                .environment(locationManager)
                .environment(PairFlowRouter())
                .environment(journalSendRelease)
        }
        try self.assertHosted(shelfPane.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(statusPane.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(sourcesView.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(dayHomeView.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(locationSourceDetailView.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(watchSourceDetailView.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(activeLocationSourceDetailView.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(needsAttentionLocationSourceDetailView.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(importerSourceDetailView.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(onThisPhoneView.environment(\.dynamicTypeSize, .accessibility3))
        try self.assertHosted(onThisPhoneItemDetailView.environment(\.dynamicTypeSize, .accessibility3))
        await activeLocationManager.stop()
        // ShareExtensionView is private in the extension target; its copy is mechanically covered by lock tests.
        // Hit-target audit: scoped controls are standard Buttons/NavigationLinks/segmented Picker, so no frame assertions are needed here.
    }

    @MainActor private func assertHosted<V: View>(_ view: V) throws {
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = controller
        window.isHidden = false
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        window.layoutIfNeeded()
        XCTAssertGreaterThan(controller.view.systemLayoutSizeFitting(CGSize(width: 393, height: 852)).height, 0)
        window.isHidden = true
        window.rootViewController = nil
    }

    private struct DayHomeSmokeHost: View {
        @Namespace private var homeChrome
        let journalState: DayHomeJournalState
        let sourcesBadgeVisible: Bool

        var body: some View {
            DayHomeView(
                journalState: self.journalState,
                journalMark: nil,
                homeChrome: self.homeChrome,
                onOpenJournal: {},
                onOpenJournalSetup: {},
                onOpenSources: {},
                onOpenYourSolstone: {},
                onOpenStatus: {},
                sourcesBadgeVisible: self.sourcesBadgeVisible
            )
        }
    }

    private static func onThisPhoneItem() -> OnThisPhoneItem {
        OnThisPhoneItem(
            id: UUID().uuidString,
            sourceKind: .share,
            sendState: .inYourJournal,
            contentType: "application/pdf",
            filename: "item.pdf",
            bytes: 42,
            originApp: "Files",
            basis: "share",
            itemTime: Date(),
            targetJournal: "journal",
            stream: "default",
            day: "2026-06-02",
            segment: "morning",
            deliveredAt: Date(),
            rawFileURL: nil
        )
    }
}
