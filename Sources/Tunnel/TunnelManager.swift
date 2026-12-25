// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import SolstoneSPL
import Crypto
import os

private let log = Logger(subsystem: "app.solstone.swift", category: "tunnel")
private let brokerWaitCadence = Duration.seconds(30)
private let maximumSnapshotCandidateLines = 6
private let notEntitledAutoReconnectLimit = 3
private let openWakeSpacing = Duration.milliseconds(1_500)
private let openWakeWindow = Duration.seconds(10)
private let openWakeLimit = 3

private enum PathInterfaceBucket: String, Sendable {
    case wifi
    case cellular
    case other
}

private struct PathMeaningfulSignature: Equatable, Sendable {
    let interface: PathInterfaceBucket
    let isSatisfied: Bool
}

#if DEBUG && targetEnvironment(simulator)
struct IntegrationGateCandidateBuildSummary: Sendable, Equatable {
    let originalLocalEndpointCount: Int
    let cachedDirectCandidateCount: Int
    let bootstrapDirectCandidateCount: Int
    let returnedDirectCandidateCount: Int
    let returnedRelayCandidateCount: Int
}

private struct IntegrationGateRelayOnlyCandidatePolicy: Sendable {
    func bootstrapPairing(from pairing: StoredPairing) -> StoredPairing {
        StoredPairing(
            instanceID: pairing.instanceID,
            homeLabel: pairing.homeLabel,
            relayEndpoint: pairing.relayEndpoint,
            fingerprint: pairing.fingerprint,
            clientCertPEM: pairing.clientCertPEM,
            clientKeyPEM: pairing.clientKeyPEM,
            caChainPEM: pairing.caChainPEM,
            relayEnrollment: pairing.relayEnrollment,
            localEndpoints: [],
            pairedAt: pairing.pairedAt
        )
    }

    func filterCachedCandidates(_ candidates: [TransportEndpoint]) -> [TransportEndpoint] {
        candidates.filter { endpoint in
            if case .lan = endpoint {
                return false
            }
            return true
        }
    }
}
#endif

enum RedriveTrigger: Sendable, Equatable {
    case networkChanged
    case foreground
    case cadence
    case manual

    var label: String {
        switch self {
        case .networkChanged:
            return AppStrings.ios_tunnel_label4()
        case .foreground:
            return AppStrings.ios_tunnel_label2()
        case .cadence:
            return AppStrings.ios_tunnel_label()
        case .manual:
            return AppStrings.ios_tunnel_label3()
        }
    }
}

enum ReconnectReasonBucket: String, CaseIterable, Sendable {
    case transportClosed
    case pathChanged
    case probeFailed
    case keepaliveMissed
    case connectFailed
    case watchdogTimeout
    case pathRestore
    case other

    var exportLabel: String {
        switch self {
        case .transportClosed:
            return AppStrings.ios_tunnel_transportclosed()
        case .pathChanged:
            return AppStrings.ios_tunnel_pathchanged()
        case .probeFailed:
            return AppStrings.ios_tunnel_probefailed()
        case .keepaliveMissed:
            return AppStrings.ios_tunnel_keepalivemissed()
        case .connectFailed:
            return AppStrings.ios_tunnel_exportlabel()
        case .watchdogTimeout:
            return AppStrings.ios_tunnel_exportlabel4()
        case .pathRestore:
            return AppStrings.ios_tunnel_exportlabel3()
        case .other:
            return AppStrings.ios_tunnel_exportlabel2()
        }
    }
}

private enum ReconnectReason: Sendable, Equatable {
    case transportClosed(TunnelError)
    case pathChanged
    case probeFailed
    case keepaliveMissed

    var tunnelError: TunnelError {
        switch self {
        case .transportClosed(let error):
            return error
        case .pathChanged, .probeFailed, .keepaliveMissed:
            return .muxTeardown
        }
    }

    var bucket: ReconnectReasonBucket {
        switch self {
        case .transportClosed:
            return .transportClosed
        case .pathChanged:
            return .pathChanged
        case .probeFailed:
            return .probeFailed
        case .keepaliveMissed:
            return .keepaliveMissed
        }
    }

    var logLabel: String {
        switch self {
        case .transportClosed:
            return AppStrings.ios_tunnel_transportclosed()
        case .pathChanged:
            return AppStrings.ios_tunnel_pathchanged()
        case .probeFailed:
            return AppStrings.ios_tunnel_probefailed()
        case .keepaliveMissed:
            return AppStrings.ios_tunnel_keepalivemissed()
        }
    }
}

private enum ReactiveTokenRefreshDecision: Sendable {
    case retry(StoredPairing)
    case noPairing
    case unreachable
}

/// The retry the timer is asleep on: the attempt it follows, and when it is due.
private struct ArmedRetry: Sendable {
    var epoch: UInt64?
    let dueAt: ContinuousClock.Instant
    /// Set when a dial starts ahead of this retry, which then still stands if that dial fails.
    var standsBehindDial = false
}

private struct BrokerWaitEpisode: Sendable {
    let startedAt: ContinuousClock.Instant
    var reraceCount: Int
    var nextCadenceDeadline: ContinuousClock.Instant?
    var pausedBecauseInactive: Bool
}

private enum AttemptTelemetryCompleteness: String, Sendable {
    case active
    case complete
    case unavailable
}

private enum UnfinishedAttemptReason: String, Sendable {
    case rerace
    case ended
}

private struct CandidateAttemptTelemetry: Sendable {
    let ordinal: Int
    let route: TunnelAttemptRoute
    let startedAt: ContinuousClock.Instant
    var phase: TunnelAttemptPhase
    var unfinishedReason: UnfinishedAttemptReason?
}

/// A connect attempt that has not ended yet. `archiveAttempt` turns it into an `AttemptReport`.
private struct OpenAttempt: Sendable {
    let epoch: UInt64
    let startedAt: Date
    let network: AttemptNetwork
    var dialStartedAt: Date?
    var dialCount = 0
    var dialedCount = 0
    /// What the last dial's routes reported, and how many did, held while a re-dial builds its
    /// candidates: the live telemetry is cleared before the new dial begins, and until then the
    /// fields above are still the last dial's.
    var heardBeforeRedial: [AttemptReport.Candidate]?
    var candidateTelemetryTotalBeforeRedial: Int?
}

private struct HomeListenerObservation: Sendable {
    let journalFingerprint: String
    let connectionEpoch: UInt64
    let probeSequence: UInt64
    let generation: Int
    let observedAt: ContinuousClock.Instant
}

private struct NetworkStatusPayload: Decodable, Sendable {
    let relayListenGeneration: Int?

    enum CodingKeys: String, CodingKey {
        case relayListenGeneration = "relay_listen_generation"
    }
}

/// A journal address as it appears in logs, the snapshot and the owner's screens:
/// `host:port`, with an IPv6 literal (and any `%zone`) inside brackets.
nonisolated enum JournalAddress {
    static func display(host: String, port: Int) -> String {
        if host.contains(":"), !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }
}

/// How a direct address fared in the last dial that reached no candidate.
nonisolated enum TriedAddressOutcome: Equatable, Sendable {
    case noAnswer
    case couldNotProveJournal
    case couldNotConnect

    var ownerText: String {
        switch self {
        case .noAnswer:
            return AppStrings.ios_tunnel_ownertext3()
        case .couldNotProveJournal:
            return AppStrings.ios_tunnel_ownertext()
        case .couldNotConnect:
            return AppStrings.ios_tunnel_ownertext2()
        }
    }
}

/// The direct addresses the last failed dial tried, one row per `host:port`.
nonisolated struct TriedAddresses: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let address: String
        let outcome: TriedAddressOutcome
    }

    let entries: [Entry]
    /// Mirrors the snapshot's "candidate outcomes omitted" count.
    let omittedCount: Int

    /// The lines the status screen lists under "addresses tried": one per
    /// address, then "and N more" when some outcomes were omitted.
    var ownerLines: [String] {
        var lines = self.entries.map { AppStrings.ios_frame_tunnelmanager_n247("\($0.address)", "\($0.outcome.ownerText)") }
        if self.omittedCount > 0 {
            lines.append(AppStrings.ios_tunnel_ownerlines("\(self.omittedCount)"))
        }
        return lines
    }
}

@Observable
final class TunnelManager {
    var state: TunnelState = .disconnected {
        didSet {
            if case .connected(let port, _) = state {
                if let homeJobs {
                    homeJobs.connected(localPort: port, connectionEpoch: self.connectionEpoch)
                } else {
                    journalVersion?.connected(localPort: port)
                }
            } else {
                homeJobs?.disconnected()
                journalVersion?.disconnected()
                self.connectedAddress = nil
                self.connectedDirectEndpoint = nil
#if SOLSTONE_SPL2
                self.connectedPairingGen = nil
                self.connectedMutationGen = nil
#endif
            }
            switch state {
            case .error, .waitingForHome:
                self.publishTriedAddressesIfUnselected()
            case .connected, .connecting, .disconnected:
                self.lastFailedDial = nil
            }
            if state != oldValue {
                self.onStateChanged?(state)
            }
        }
    }
    @ObservationIgnored var onStateChanged: (@MainActor (TunnelState) -> Void)?
    /// The app has bound this loopback port, and nothing has been told about it yet.
    @ObservationIgnored var onPortBound: @MainActor (Int) -> Void = { port in
        JournalPageFence.shared.retirePages(notOn: port)
    }
    /// The app is known to hold this loopback port while in front: it has just bound it, or a
    /// connection to it was seen to arrive here since the app last left the background.
    @ObservationIgnored var onPortHeld: @MainActor (Int) -> Void = { port in
        JournalPageFence.shared.beginOpening(port: port)
    }
    /// Rises each time the app enters the background and each time it leaves. iOS may take the
    /// listener in between, so nothing learned about the port holds across a change.
    @ObservationIgnored private var backgroundEdges: UInt64 = 0
    /// The stretch in front during which the current port was seen to be ours.
    @ObservationIgnored private var portSeenDuring: UInt64?
    /// The direct addresses the last dial tried when it reached none of them.
    private(set) var lastFailedDial: TriedAddresses?
    /// Peers that answered where the paired journal was expected, one per address, direct addresses
    /// first. Beside `state`, never feeding it. In memory only: a restart clears them, and there is
    /// no dismiss.
    private(set) var unknownJournals: [UnknownJournalNotice] = []
    /// The address the current connection won through, or "the relay".
    private(set) var connectedAddress: String?
    /// The direct address the current connection won through; nil through the relay.
    @ObservationIgnored private var connectedDirectEndpoint: LocalEndpoint?
#if SOLSTONE_SPL2
    @ObservationIgnored private var connectedPairingGen: UInt64?
    @ObservationIgnored private var connectedMutationGen: UInt64?
    @ObservationIgnored private var keyedRevocationInFlight = false
#endif
    private var ordinaryAdmissionClosed = false
    private(set) var migrationRecoveryState: DeviceMigrationRecoveryState?
    static let connectedThroughRelay = AppStrings.ios_tunnel_connectedthroughrelay()
    /// The winning direct address; nil when the relay won or the winner is unknown.
    var connectedDirectAddress: String? {
        self.connectedAddress == Self.connectedThroughRelay ? nil : self.connectedAddress
    }
    @ObservationIgnored let store: PairingCredentialStore
    @ObservationIgnored private let homeJobs: HomeAuthenticatedJobs?
    @ObservationIgnored private let migrationCoordinator: DeviceMigrationCoordinator?
    @ObservationIgnored private let journalVersion: JournalVersionMetadata?
    @ObservationIgnored private let transport: any Transporting
    @ObservationIgnored private let ageGate: AgeSignalGate
    @ObservationIgnored private let endpointCache: EndpointCache
    @ObservationIgnored private let pathMonitor: PathMonitor
    @ObservationIgnored private let loadPairing: @Sendable () throws -> StoredPairing?
    @ObservationIgnored private let savePairing: @Sendable (StoredPairing) throws -> Void
    @ObservationIgnored private let deletePairing: @Sendable () throws -> Void
    @ObservationIgnored private let deviceTokenRefresher: DeviceTokenRefresher
    @ObservationIgnored let probeSession: URLSession
    @ObservationIgnored private let loopback: LoopbackGuard
    @ObservationIgnored private let probeURLBuilder: @Sendable (Int) -> URL?
    @ObservationIgnored private let activeLocalTransferCountProvider: @Sendable @MainActor () -> Int
    @ObservationIgnored private let deriveClaimedMark: @Sendable (String) async -> JournalMark?
    /// The pairing the current notices were seen against. A sighting only means anything against
    /// the journal this device expected.
    @ObservationIgnored private var unknownJournalPairingKey: String?
    /// One Argon2 per jid at a time. A jid can answer at more than one place.
    @ObservationIgnored private var claimedMarkDerivations: [String: Task<JournalMark?, Never>] = [:]
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var pairingReconnectTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// Describes `retryTask`, and means nothing once that is nil.
    @ObservationIgnored private var armedRetry: ArmedRetry?
    @ObservationIgnored private var recentOpenWakes: [ContinuousClock.Instant] = []
    @ObservationIgnored private var connectWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var brokerWaitCadenceTask: Task<Void, Never>?
    @ObservationIgnored private var waitingRedriveTask: Task<Void, Never>?
    @ObservationIgnored private var waitingRedriveID: UInt64?
    @ObservationIgnored private var nextWaitingRedriveID: UInt64 = 0
    @ObservationIgnored private var livenessProbeTask: Task<Void, Never>?
    @ObservationIgnored private let connectDeadline: Duration
    @ObservationIgnored private let clock: any TunnelClock
    @ObservationIgnored private var probeWatchdog: ProbeWatchdog
    @ObservationIgnored private var reconnectBackoff: ReconnectBackoff
    @ObservationIgnored private let healthyProbeInterval: Duration
    @ObservationIgnored let backgroundProbeInterval: Duration
    @ObservationIgnored var isBackgroundAutoReconnectAllowed: @MainActor () -> Bool
    @ObservationIgnored private let fallbackScenePhase: @MainActor () -> TunnelScenePhase
    @ObservationIgnored private var lastAppliedTransportInBackground = false
    @ObservationIgnored private var livenessProbeEpoch: UInt64?
    /// The last probe's answer, so an unchanged healthy answer is not logged every few seconds.
    @ObservationIgnored private var lastProbeAlive: Bool?
    @ObservationIgnored private var lastSuccessfulProbe: UInt64 = 0
    @ObservationIgnored private var uploadProbeDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var consecutiveNotEntitled = 0
    @ObservationIgnored private(set) var lastScheduledReconnectDelay: Duration?
    var reconnectCountdown: Int?
    var currentPathStatus: NetworkPathStatus?
    var isNetworkSatisfied: Bool?
    var currentInterfaceIsWiFi: Bool?
    /// When the journal last answered on the current connection: a probe, inbound bytes or an
    /// acknowledged transfer. Nil until the journal first answers on a connection.
    var lastHeardAt: Date?
    var connectionHeardSink: ConnectionHeardSink?
    private(set) var dialedPairingIdentity: String?
    @ObservationIgnored private var lastEmittedPathSignature: PathMeaningfulSignature?
    /// Outlives a monitoring stop, which clears the one above to re-arm the reconnect: a restart on
    /// the same network is not a path change worth a log line.
    @ObservationIgnored private var lastLoggedPathSignature: PathMeaningfulSignature?
    @ObservationIgnored private var redriveBaselineSignature: PathMeaningfulSignature?
    var consecutiveKeepaliveFailures: Int = 0
    var reconnectCount: Int = 0
    var reconnectReasonCounts: [ReconnectReasonBucket: Int] = [:]
    var inboundClosedFaultCounts: [String: Int] = [:]
    @ObservationIgnored private var reconnectOccurredAt: [Date] = []
    @ObservationIgnored private var connectionStages: [ConnectionStage] = []
    @ObservationIgnored private let diagnosticLog: DiagnosticLog?
    @ObservationIgnored private var ownerConnectSuccessBannerArmed = false
    @ObservationIgnored private var pendingReconnectReason: ReconnectReasonBucket?
    @ObservationIgnored private(set) var connectionEpoch: UInt64 = 0
    @ObservationIgnored private var nextAttemptEpoch: UInt64 = 0
    @ObservationIgnored private var activeAttemptEpoch: UInt64?
    @ObservationIgnored private var activeAttemptPermit = PairingMutationPermit()
    @ObservationIgnored private var brokerWaitEpisode: BrokerWaitEpisode?
    @ObservationIgnored private(set) var scenePhase: TunnelScenePhase = .inactive
    @ObservationIgnored private(set) var hasReceivedScenePhase = false
    @ObservationIgnored private var telemetryCompleteness: AttemptTelemetryCompleteness = .unavailable
    @ObservationIgnored private var candidateTelemetry: [Int: CandidateAttemptTelemetry] = [:]
    @ObservationIgnored private var candidateEndpointByOrdinal: [Int: TransportEndpoint] = [:]
    @ObservationIgnored private var candidateTelemetryTotal = 0
    @ObservationIgnored private var currentDialGeneration: UInt64 = 0
    @ObservationIgnored private var currentTelemetryEpoch: UInt64?
    @ObservationIgnored private var journalFingerprint: String?
    @ObservationIgnored private var latestListenerObservation: HomeListenerObservation?
    @ObservationIgnored private var latestProbeSequence: UInt64 = 0
    @ObservationIgnored private var latestStartedProbeSequenceByEpoch: [UInt64: UInt64] = [:]
    @ObservationIgnored private var openAttempt: OpenAttempt?
    @ObservationIgnored private(set) var lastAttempt: AttemptReport?
    /// The last attempt that failed or ran out of time, kept when a later one is cancelled or works.
    @ObservationIgnored private(set) var lastFailedAttempt: AttemptReport?
    /// How every attempt since launch ended. Unlike the reconnect counters, nothing resets it.
    @ObservationIgnored private(set) var attemptOutcomeCounts: [AttemptOutcome.Kind: Int] = [:]
    @ObservationIgnored let recentConnections: RecentConnectionLog
#if DEBUG
    /// Every report in order, for tests that check an attempt was recorded exactly once.
    @ObservationIgnored private(set) var archivedAttemptsForTesting: [AttemptReport] = []
#endif
#if DEBUG && targetEnvironment(simulator)
    @ObservationIgnored private var integrationGateRelayOnlyCandidatePolicy: IntegrationGateRelayOnlyCandidatePolicy?
    @ObservationIgnored private(set) var integrationGateCandidateBuildSummary: IntegrationGateCandidateBuildSummary?
    @ObservationIgnored private(set) var integrationGateLastTransportStage: TransportStage?
    @ObservationIgnored private(set) var integrationGateLastReconnectReasonBucket: ReconnectReasonBucket?
#endif

    init(
        transport: (any Transporting)? = nil,
        endpointCache: EndpointCache = .shared,
        pathMonitor: PathMonitor = PathMonitor(),
        loadPairing: @escaping @Sendable () throws -> StoredPairing? = { try SPLRuntime.keychainStore.load() },
        savePairing: @escaping @Sendable (StoredPairing) throws -> Void = { try SPLRuntime.keychainStore.save($0) },
        deletePairing: @escaping @Sendable () throws -> Void = { try SPLRuntime.keychainStore.delete() },
        store: PairingCredentialStore? = nil,
        deviceTokenRefresher: DeviceTokenRefresher = DeviceTokenRefresher(clientInfo: SPLRuntime.clientInfo),
        // why: outlasts the tunnel library's 15 s race budget, so the library's own
        // per-candidate outcome reaches the status pane before this watchdog cuts in.
        connectDeadline: Duration = .seconds(20),
        clock: any TunnelClock = LiveTunnelClock(),
        probeSession: URLSession = AuthenticatedHomeClient.sharedEphemeralLoopbackSession,
        probeURLBuilder: @escaping @Sendable (Int) -> URL? = { localPort in
            URL(string: "http://127.0.0.1:\(localPort)/app/network/api/status")
        },
        probeWatchdogPolicy: ProbeWatchdogPolicy = ProbeWatchdogPolicy(
            // On an idle line a check takes at most six seconds. An upload can
            // delay a check, but waiting for the answer never renews reachability.
            healthyInterval: .seconds(3),
            // why: inbound bytes prove tunnel liveness; a failed probe more likely indicts the probe path than the tunnel.
            // iOS runs silent=2 / activeInbound=6 deliberately because stronger liveness evidence warrants the higher bar.
            silentFailureLimit: 2,
            activeInboundFailureLimit: 6
        ),
        // why: in the background nothing shows the connection, so a healthy line is probed
        // every 18 s to stay inside the journal's 30 s active window; a failed probe keeps the watchdog's cadence.
        backgroundProbeInterval: Duration = .seconds(18),
        isBackgroundAutoReconnectAllowed: @escaping @MainActor () -> Bool = { false },
        fallbackScenePhase: @escaping @MainActor () -> TunnelScenePhase = { ObserverBackgroundTunnelCoordinator.applicationScenePhase() },
        random: @escaping @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) },
        activeLocalTransferCountProvider: @escaping @Sendable @MainActor () -> Int = { 0 },
        diagnosticLog: DiagnosticLog? = nil,
        recentConnections: RecentConnectionLog = RecentConnectionLog(),
        journalVersion: JournalVersionMetadata? = nil,
        homeJobs: HomeAuthenticatedJobs? = nil,
        migrationCoordinator: DeviceMigrationCoordinator? = nil,
        automaticallyReconnectOnCredentialReplacement: Bool = true,
        deriveClaimedMark: @escaping @Sendable (String) async -> JournalMark? = { await JournalMarkDerivation.mark(forClaimedJournalID: $0) },
        ageGate: AgeSignalGate = .live,
        loopback: LoopbackGuard = .shared
    ) {
        self.loopback = loopback
        let effectiveStore = store ?? PairingCredentialStore(
            loadPairing: loadPairing,
            savePairing: savePairing,
            deletePairing: deletePairing
        )
        self.store = effectiveStore
        self.homeJobs = homeJobs
        self.migrationCoordinator = migrationCoordinator
        self.journalVersion = journalVersion
#if SOLSTONE_SPL2
        self.transport = transport ?? CFTunnelTransport.makeTransport(store: effectiveStore, diagnosticLog: diagnosticLog)
#else
        self.transport = transport ?? CFTunnelTransport(diagnosticLog: diagnosticLog, loadPairing: { try effectiveStore.load() })
#endif
        self.ageGate = ageGate
        self.endpointCache = endpointCache
        self.pathMonitor = pathMonitor
        self.loadPairing = { try effectiveStore.load() }
        self.savePairing = savePairing
        self.deletePairing = deletePairing
        self.deviceTokenRefresher = deviceTokenRefresher
        self.probeSession = probeSession
        self.probeURLBuilder = probeURLBuilder
        self.activeLocalTransferCountProvider = activeLocalTransferCountProvider
        self.deriveClaimedMark = deriveClaimedMark
        self.connectDeadline = connectDeadline
        self.clock = clock
        self.healthyProbeInterval = probeWatchdogPolicy.healthyInterval
        self.backgroundProbeInterval = backgroundProbeInterval
        self.isBackgroundAutoReconnectAllowed = isBackgroundAutoReconnectAllowed
        self.fallbackScenePhase = fallbackScenePhase
        self.probeWatchdog = ProbeWatchdog(policy: probeWatchdogPolicy, random: random)
        // why: SolstoneSPL prescribes the reconnect table; the app only schedules the chosen step.
        self.reconnectBackoff = ReconnectBackoff(schedule: .default, random: random)
        self.diagnosticLog = diagnosticLog
        self.recentConnections = recentConnections
        effectiveStore.registerOnCredentialInvalidation { [weak self] in
            self?.closeOrdinaryAdmission()
            self?.adoptUnknownJournalPairingKey(nil)
        }
        effectiveStore.registerOnCredentialReplacement { [weak self] in
            guard let self else { return }
            self.closeOrdinaryAdmission()
            self.adoptUnknownJournalPairingKey(self.store.snapshot().pairing.map(Self.unknownJournalPairingKey))
            guard automaticallyReconnectOnCredentialReplacement else { return }
            Task { @MainActor in await self.reconnectAfterPairingChange() }
        }
        migrationCoordinator?.bindControlPreparation { [weak self] challenged in
            guard let self else { throw CancellationError() }
            let permit = self.activeAttemptPermit
            var refreshedPairing: StoredPairing?
            if challenged {
                switch await self.refreshAfterAuthChallenge(permit: permit) {
                case .retry(let pairing): refreshedPairing = pairing
                case .noPairing: throw TunnelError.revoked
                case .unreachable: throw TunnelError.unreachable
                }
            }
            let (candidates, snapshot) = try await self.candidateList(pairingOverride: refreshedPairing, permit: permit)
            guard permit.isValid, !Task.isCancelled, let pairing = snapshot.pairing else { throw CancellationError() }
            return DeviceMigrationCoordinator.ControlPreparation(pairing: pairing, candidates: candidates)
        }
    }

    var activeConnection: (port: Int, epoch: UInt64)? {
        guard !self.ordinaryAdmissionClosed,
              case .connected(let port, _) = self.state else { return nil }
        return (port, self.connectionEpoch)
    }

    func closeOrdinaryAdmission() {
        self.ordinaryAdmissionClosed = true
        self.homeJobs?.disconnected()
        self.journalVersion?.disconnected()
    }

    func disconnectIfPairingInvalidated(generation: UInt64) async {
        let snapshot = self.store.snapshot()
        guard snapshot.pairing == nil
                || (snapshot.pairingGeneration == generation && snapshot.deviceOwnerID == nil) else { return }
        await self.disconnect(reason: .pairingInvalidated)
        self.clearConnectionHistory()
    }

    var transportGenerationSnapshot: TransportGenerationSnapshot {
        self.transport.generationSnapshot
    }

    private func beginAttempt() -> UInt64 {
        // Before the telemetry below is cleared: an attempt nothing ended still gets its record.
        self.archiveAttempt(epoch: self.openAttempt?.epoch, outcome: .abandoned)
        self.activeAttemptPermit.cancel()
        self.activeAttemptPermit = PairingMutationPermit()
        self.nextAttemptEpoch &+= 1
        self.activeAttemptEpoch = self.nextAttemptEpoch
        self.uploadProbeDeadline = nil
        self.currentTelemetryEpoch = self.nextAttemptEpoch
        self.candidateTelemetry = [:]
        self.candidateTelemetryTotal = 0
        self.telemetryCompleteness = .unavailable
        self.openAttempt = OpenAttempt(
            epoch: self.nextAttemptEpoch,
            startedAt: Date(),
            network: self.currentAttemptNetwork
        )
        return self.nextAttemptEpoch
    }

    private var currentAttemptNetwork: AttemptNetwork {
        switch self.currentPathStatus.map(self.pathInterfaceBucket) {
        case .wifi: .wifi
        case .cellular: .cellular
        case .other: .other
        case nil: .unknown
        }
    }

    /// Records how an attempt ended, once. The first caller wins: an attempt already archived, or
    /// replaced by a newer one, is left as it was, so a teardown that follows a failure or a
    /// success adds nothing. Callers archive before their first side effect, while the telemetry
    /// is still the attempt's own.
    private func archiveAttempt(epoch: UInt64?, outcome: AttemptOutcome) {
        guard let open = self.openAttempt, open.epoch == epoch else { return }
        self.openAttempt = nil
        let report = AttemptReport(
            epoch: open.epoch,
            startedAt: open.startedAt,
            dialStartedAt: open.dialStartedAt,
            endedAt: Date(),
            dialCount: open.dialCount,
            dialedCount: open.dialedCount,
            reportedCount: open.candidateTelemetryTotalBeforeRedial ?? self.candidateTelemetryTotal,
            network: open.network,
            outcome: outcome,
            candidates: open.heardBeforeRedial ?? self.heardCandidates()
        )
        self.attemptOutcomeCounts[outcome.kind, default: 0] += 1
        self.diagnosticLog?.append(
            category: .tunnel,
            severity: outcome.isFailure ? .warning : .info,
            message: AppStrings.ios_tunnel_attempt_logmessage(outcome.code),
            detail: report.detailLines(formatter: DiagnosticTimestamp.makeFormatter()).joined(separator: "; ")
        )
        self.lastAttempt = report
        if outcome.isFailure {
            self.lastFailedAttempt = report
        }
#if DEBUG
        self.archivedAttemptsForTesting.append(report)
#endif
    }

    private func heardCandidates() -> [AttemptReport.Candidate] {
        self.candidateTelemetry.values.sorted { $0.ordinal < $1.ordinal }.map {
            AttemptReport.Candidate(
                ordinal: $0.ordinal,
                route: $0.route,
                address: self.candidateAddress(ordinal: $0.ordinal, route: $0.route),
                phase: $0.phase
            )
        }
    }

    /// The reports and rows describe a journal this device no longer expects. The counts describe
    /// the app, so they stay.
    private func clearConnectionHistory() {
        self.lastAttempt = nil
        self.lastFailedAttempt = nil
        self.recentConnections.clear()
    }

    private func isCurrentAttempt(_ epoch: UInt64) -> Bool {
        self.activeAttemptEpoch == epoch
    }

    private func retireAttempt() {
        self.activeAttemptPermit.cancel()
        self.activeAttemptEpoch = nil
        self.currentTelemetryEpoch = nil
    }

    private var effectiveScenePhase: TunnelScenePhase {
        self.hasReceivedScenePhase ? self.scenePhase : self.fallbackScenePhase()
    }

    func receiveScenePhase(_ phase: TunnelScenePhase) {
        let priorSceneWasBackground = self.hasReceivedScenePhase && self.scenePhase == .background
        let priorActive = self.hasReceivedScenePhase && self.scenePhase == .active
        let wasTransportInBackground = self.lastAppliedTransportInBackground
        self.hasReceivedScenePhase = true
        self.scenePhase = phase
        let inBackground = phase == .background
        if inBackground != priorSceneWasBackground {
            self.backgroundEdges &+= 1
        }
        self.loopback.appMoved(toBackground: inBackground)
        if inBackground {
            self.recentConnections.noteAlive(self.lastHeardAt)
        }
        if !inBackground, priorSceneWasBackground || wasTransportInBackground {
            self.resumeForegroundProbe()
        }
        if inBackground != self.lastAppliedTransportInBackground {
            self.lastAppliedTransportInBackground = inBackground
            // Read the phase when this runs, so a quick round trip cannot leave a stale cadence.
            Task { @MainActor [weak self] in
                guard let self else { return }
                let desired = self.effectiveScenePhase == .background
                self.lastAppliedTransportInBackground = desired
                await self.transport.setInBackground(desired)
            }
        }
        guard self.brokerWaitEpisode != nil else { return }
        switch phase {
        case .active:
            guard !priorActive || self.brokerWaitEpisode?.pausedBecauseInactive == true else { return }
            self.brokerWaitEpisode?.pausedBecauseInactive = false
            guard self.brokerWaitEpisode != nil else { return }
            Task { @MainActor [weak self] in
                await self?.redriveFromWaitingForHome(reason: .foreground)
            }
        case .inactive, .background:
            self.brokerWaitEpisode?.pausedBecauseInactive = true
            self.cancelBrokerWaitCadence()
        }
    }

    private func startBrokerWaitEpisodeIfNeeded() {
        if self.brokerWaitEpisode == nil {
            self.brokerWaitEpisode = BrokerWaitEpisode(
                startedAt: self.clock.monotonicNow(),
                reraceCount: 0,
                nextCadenceDeadline: nil,
                pausedBecauseInactive: self.effectiveScenePhase != .active
            )
        }
        self.armBrokerWaitCadence()
    }

    private func clearBrokerWaitEpisode() {
        self.cancelBrokerWaitCadence()
        self.brokerWaitEpisode = nil
    }

#if DEBUG && targetEnvironment(simulator)
    func installIntegrationGateRelayOnlyCandidatePolicy() {
        self.integrationGateRelayOnlyCandidatePolicy = IntegrationGateRelayOnlyCandidatePolicy()
        self.integrationGateCandidateBuildSummary = nil
    }

    func clearIntegrationGateRelayOnlyCandidatePolicy() {
        self.integrationGateRelayOnlyCandidatePolicy = nil
        self.integrationGateCandidateBuildSummary = nil
    }

    var integrationGateActiveProductionUploadCount: Int {
        self.activeLocalTransferCountProvider()
    }
#endif

    func revalidateConnectedTunnelForForeground() async -> Bool {
        guard let entry = self.activeConnection else { return false }
        guard let attemptEpoch = self.activeAttemptEpoch else { return false }
        guard let result = await self.probeConnection(automatic: true) else { return false }
        guard self.activeConnection?.epoch == entry.epoch, self.isCurrentAttempt(attemptEpoch) else { return false }
        guard result.alive else {
            await self.forceReconnect(reason: .probeFailed, epoch: attemptEpoch)
            return false
        }
        return true
    }

    private func appendStage(_ kind: ConnectionStageKind, detail: String? = nil) {
        let stage = ConnectionStage(id: kind, status: .active, startTime: .now)
        self.connectionStages.append(stage)
        self.diagnosticLog?.append(category: .tunnel, message: AppStrings.ios_presentation_tunnelmanager_n10("\(kind.rawValue)", "\(detail.map { " (\($0))" } ?? "")"))
    }

    private func completeStage(_ kind: ConnectionStageKind, detail: String? = nil) {
        guard let index = self.connectionStages.firstIndex(where: { $0.kind == kind }) else { return }
        self.connectionStages[index].status = .done
        if let start = self.connectionStages[index].startTime {
            self.connectionStages[index].duration = Double((ContinuousClock.now - start) / .seconds(1))
        }
        let durationSegment = self.connectionStages[index].duration.map { String(format: " (%.1fs)", $0) } ?? ""
        self.diagnosticLog?.append(
            category: .tunnel,
            message: AppStrings.ios_tunnel_completestage("\(kind.rawValue)", "\(durationSegment)", "\(detail.map { " (\($0))" } ?? "")")
        )
    }

    private func cancelStage(_ kind: ConnectionStageKind) {
        guard let index = self.connectionStages.firstIndex(where: { $0.kind == kind && $0.status == .active }) else { return }
        self.connectionStages[index].status = .cancelled
        if let start = self.connectionStages[index].startTime {
            self.connectionStages[index].duration = Double((ContinuousClock.now - start) / .seconds(1))
        }
        self.diagnosticLog?.append(category: .tunnel, message: AppStrings.ios_presentation_tunnelmanager_n16("\(kind.rawValue)"))
    }

    @discardableResult
    private func markUnfinishedCandidates(_ reason: UnfinishedAttemptReason) -> Bool {
        var markedAny = false
        for ordinal in self.candidateTelemetry.keys {
            guard let candidate = self.candidateTelemetry[ordinal], candidate.unfinishedReason == nil else { continue }
            switch candidate.phase {
            case .selected, .failed, .cancelled:
                continue
            case .started, .waitingForBroker, .transportReady:
                markedAny = true
                self.candidateTelemetry[ordinal]?.unfinishedReason = reason
            }
            self.diagnosticLog?.append(
                category: .tunnel,
                message: self.candidateLine(for: ordinal, elapsed: self.elapsedCandidateMilliseconds(ordinal))
            )
        }
        return markedAny
    }

    private func elapsedCandidateMilliseconds(_ ordinal: Int) -> Int {
        guard let candidate = self.candidateTelemetry[ordinal] else { return 0 }
        return Int(candidate.startedAt.duration(to: self.clock.monotonicNow()) / .milliseconds(1))
    }

    private func candidateLine(for ordinal: Int, elapsed: Int? = nil) -> String {
        guard let candidate = self.candidateTelemetry[ordinal] else { return AppStrings.ios_tunnel_candidateline2("\(ordinal)") }
        let route = candidate.route.diagnosticLabel
        let phase = candidate.unfinishedReason.map { AppStrings.ios_tunnel_phase6("\($0.rawValue)") }
            ?? candidate.phase.diagnosticLabel
        let milliseconds: Int
        if let elapsed { milliseconds = elapsed } else {
            switch candidate.phase {
            case .started: milliseconds = self.elapsedCandidateMilliseconds(ordinal)
            case .waitingForBroker(let value), .transportReady(let value), .selected(let value), .failed(_, let value), .cancelled(let value):
                milliseconds = value
            }
        }
        let address = self.candidateAddress(ordinal: ordinal, route: candidate.route).map { " → \($0)" } ?? ""
        return AppStrings.ios_tunnel_candidateline3("\(ordinal)", "\(route)", "\(phase)", "\(milliseconds)", "\(address)")
    }

    /// The dialed endpoint behind an attempt ordinal, only when its kind matches the event's route.
    private func candidateEndpoint(ordinal: Int, route: TunnelAttemptRoute) -> TransportEndpoint? {
        guard let endpoint = self.candidateEndpointByOrdinal[ordinal] else { return nil }
        switch (route, endpoint) {
        case (.relay, .relay), (.directPinned, .lan(_, _, _, false)), (.directUnpinned, .lan(_, _, _, true)):
            return endpoint
        default:
            return nil
        }
    }

    /// A direct candidate's `host:port`, or the relay's host alone. Never a relay path or token.
    private func candidateAddress(ordinal: Int, route: TunnelAttemptRoute) -> String? {
        switch self.candidateEndpoint(ordinal: ordinal, route: route) {
        case .lan(let host, let port, _, _):
            return JournalAddress.display(host: host, port: port)
        case .relay(let endpoint, _, _):
            return endpoint.host
        case nil:
            return nil
        }
    }

    private func triedAddressesFromTelemetry() -> TriedAddresses? {
        var order: [String] = []
        var outcomes: [String: TriedAddressOutcome] = [:]
        for candidate in self.candidateTelemetry.values.sorted(by: { $0.ordinal < $1.ordinal }) {
            guard case .failed(let failureClass, _) = candidate.phase,
                  case .lan(let host, let port, _, _) = self.candidateEndpoint(ordinal: candidate.ordinal, route: candidate.route)
            else { continue }
            let address = JournalAddress.display(host: host, port: port)
            let outcome: TriedAddressOutcome
            switch failureClass {
            case .tls, .unknownJournal: outcome = .couldNotProveJournal
            case .unreachable: outcome = .noAnswer
            default: outcome = .couldNotConnect
            }
            if let prior = outcomes[address] {
                if prior == .couldNotProveJournal || outcome == .couldNotProveJournal {
                    outcomes[address] = .couldNotProveJournal
                } else if prior == .noAnswer || outcome == .noAnswer {
                    outcomes[address] = .noAnswer
                }
            } else {
                order.append(address)
                outcomes[address] = outcome
            }
        }
        guard !order.isEmpty else { return nil }
        return TriedAddresses(
            entries: order.compactMap { address in outcomes[address].map { TriedAddresses.Entry(address: address, outcome: $0) } },
            omittedCount: max(self.candidateTelemetryTotal - self.candidateTelemetry.count, 0)
        )
    }

    private func publishTriedAddressesIfUnselected() {
        let selected = self.candidateTelemetry.values.contains {
            if case .selected = $0.phase { return true }
            return false
        }
        self.lastFailedDial = selected ? nil : self.triedAddressesFromTelemetry()
    }

    /// Instance and CA, not the client certificate. Moving this device to a new key keeps the
    /// journal it expects, so what was seen against that journal still stands.
    private nonisolated static func unknownJournalPairingKey(for pairing: StoredPairing) -> String {
        "\(pairing.instanceID)|\(pairing.caChainPEM)"
    }

    private func adoptUnknownJournalPairingKey(_ key: String?) {
        guard self.unknownJournalPairingKey != key else { return }
        self.unknownJournalPairingKey = key
        self.unknownJournals = []
    }

    private func noteUnknownJournal(_ sighting: UnknownJournalSighting, pairingKey: String) {
        guard pairingKey == self.unknownJournalPairingKey else { return }
        let place = UnknownJournalNotice.Place(sighting.dialled)
        let jid = sighting.claimedJournalID
        let claim: UnknownJournalNotice.Claim = jid == nil ? .noIdentity : .deriving
        if let index = self.unknownJournals.firstIndex(where: { $0.place == place }) {
            // The derivation is deliberately slow, so it runs once per jid per place, unless the
            // last try couldn't draw it.
            guard self.unknownJournals[index].claimedJournalID != jid
                    || self.unknownJournals[index].claim == .unavailable else { return }
            self.unknownJournals[index].claimedJournalID = jid
            self.unknownJournals[index].claim = claim
        } else {
            let notice = UnknownJournalNotice(place: place, claimedJournalID: jid, claim: claim)
            if case .relay = place {
                self.unknownJournals.append(notice)
            } else {
                let firstRelay = self.unknownJournals.firstIndex { $0.place == .relay }
                self.unknownJournals.insert(notice, at: firstRelay ?? self.unknownJournals.endIndex)
            }
        }
        guard let jid else { return }
        let derivation = self.claimedMarkDerivations[jid] ?? {
            let derive = self.deriveClaimedMark
            let task = Task { await derive(jid) }
            self.claimedMarkDerivations[jid] = task
            return task
        }()
        Task { @MainActor [weak self] in
            let mark = await derivation.value
            guard let self else { return }
            if self.claimedMarkDerivations[jid] == derivation {
                self.claimedMarkDerivations[jid] = nil
            }
            guard let index = self.unknownJournals.firstIndex(where: { $0.place == place }),
                  self.unknownJournals[index].claimedJournalID == jid else { return }
            self.unknownJournals[index].claim = mark.map { .mark($0) } ?? .unavailable
        }
    }

    /// An address this device no longer dials can't clear itself, so it doesn't stay.
    private func dropUnknownJournalRowsNotIn(_ candidates: [TransportEndpoint]) {
        let dialled = Set(candidates.compactMap { candidate -> String? in
            guard case .lan(let host, let port, _, _) = candidate else { return nil }
            return JournalAddress.display(host: host, port: port)
        })
        self.unknownJournals.removeAll { notice in
            guard case .address(let address) = notice.place else { return false }
            return !dialled.contains(address)
        }
    }

    /// A candidate is only ready once its handshake verified the pinned CA, so reaching this point
    /// at a place means the paired journal answered there.
    private func clearUnknownJournal(reachedOrdinal ordinal: Int, route: TunnelAttemptRoute) {
        let place: UnknownJournalNotice.Place
        switch self.candidateEndpoint(ordinal: ordinal, route: route) {
        case .lan(let host, let port, _, _):
            place = .address(JournalAddress.display(host: host, port: port))
        case .relay:
            place = .relay
        case nil:
            return
        }
        self.unknownJournals.removeAll { $0.place == place }
    }

    private func handleAttemptEvent(_ event: TunnelAttemptEvent, epoch: UInt64) {
        guard self.isCurrentAttempt(epoch), self.currentTelemetryEpoch == epoch else { return }
        let now = self.clock.monotonicNow()
        switch event.phase {
        case .transportReady, .selected:
            self.clearUnknownJournal(reachedOrdinal: event.ordinal, route: event.route)
        case .started, .waitingForBroker, .failed, .cancelled:
            break
        }
        if case .started = event.phase {
            self.candidateTelemetryTotal += 1
            guard self.candidateTelemetry[event.ordinal] != nil || self.candidateTelemetry.count < maximumSnapshotCandidateLines else {
                self.telemetryCompleteness = .active
                return
            }
            self.candidateTelemetry[event.ordinal] = CandidateAttemptTelemetry(
                ordinal: event.ordinal,
                route: event.route,
                startedAt: now,
                phase: event.phase,
                unfinishedReason: nil
            )
        } else if var existing = self.candidateTelemetry[event.ordinal] {
            existing.phase = event.phase
            self.candidateTelemetry[event.ordinal] = existing
        }
        self.telemetryCompleteness = .active
        if self.candidateTelemetry[event.ordinal] != nil {
            self.diagnosticLog?.append(category: .tunnel, message: self.candidateLine(for: event.ordinal))
        }
        // why: a refusal came from the paired journal itself, so its address is still good;
        // a peer that is not the paired journal makes the address as stale as a TLS failure.
        if case .failed(let failureClass, _) = event.phase,
           failureClass == .tls || failureClass == .unknownJournal || failureClass == .unreachable
            || failureClass == .transport {
            switch event.route {
            case .directPinned, .directUnpinned:
                if case .lan(let host, let port, let scope, _) = self.candidateEndpointByOrdinal[event.ordinal] {
                    let evictEpoch = epoch
                    Task { @MainActor [weak self] in
                        // why: eviction is fire-and-forget and epoch-guarded, matching the post-connect
                        // cache refresh precedent — this trades perfect synchrony for a bounded
                        // one-time-replay window (a concurrent candidateList() build may race this task
                        // and see the stale entry once more) instead of today's unbounded 24h accumulation.
                        guard let self, self.isCurrentAttempt(evictEpoch) else { return }
                        await self.endpointCache.evict(host: host, port: port, scope: scope)
                    }
                }
            case .relay:
                break
            }
        }
        if case .selected = event.phase {
            self.completeStage(.raceCandidates)
            if self.candidateTelemetry[event.ordinal] != nil {
                switch self.candidateEndpoint(ordinal: event.ordinal, route: event.route) {
                case .lan(let host, let port, let scope, _):
                    self.connectedAddress = JournalAddress.display(host: host, port: port)
                    self.connectedDirectEndpoint = LocalEndpoint(host: host, port: port, scope: scope)
                case .relay:
                    self.connectedAddress = Self.connectedThroughRelay
                    self.connectedDirectEndpoint = nil
                case nil:
                    self.connectedAddress = nil
                    self.connectedDirectEndpoint = nil
                }
            }
            self.lastFailedDial = nil
        } else if case .failed = event.phase {
            switch self.state {
            case .error, .waitingForHome:
                self.publishTriedAddressesIfUnselected()
            case .connected, .connecting, .disconnected:
                break
            }
        }
    }

    private func handleAttemptUpdatesFinished(epoch: UInt64) {
        guard self.isCurrentAttempt(epoch), self.currentTelemetryEpoch == epoch else { return }
        self.markUnfinishedCandidates(.ended)
        let hadUnfinishedCandidate = self.candidateTelemetry.values.contains { $0.unfinishedReason != nil }
        let hadOmittedCandidate = self.candidateTelemetryTotal > self.candidateTelemetry.count
        self.telemetryCompleteness = hadUnfinishedCandidate || hadOmittedCandidate ? .unavailable : .complete
        self.diagnosticLog?.append(
            category: .tunnel,
            message: AppStrings.ios_tunnel_candidatetelemetry("\(self.telemetryCompleteness.rawValue)")
        )
        self.publishTriedAddressesIfUnselected()
    }

    nonisolated static func candidateCountDetail(_ count: Int) -> String {
        AppStrings.ios_tunnel_candidate_count(count)
    }

    private func failActiveStage() {
        guard let index = self.connectionStages.lastIndex(where: { $0.status == .active }) else { return }
        self.connectionStages[index].status = .failed
        if let start = self.connectionStages[index].startTime {
            self.connectionStages[index].duration = Double((ContinuousClock.now - start) / .seconds(1))
        }
        self.diagnosticLog?.append(
            category: .tunnel,
            severity: .warning,
            message: AppStrings.ios_tunnel_failactivestage("\(self.connectionStages[index].kind.rawValue)")
        )
    }

    /// Join an in-progress dial, verify an already-connected tunnel is still alive,
    /// or try once during an iOS-granted source refresh.
    ///
    /// `onStartDial` fires synchronously before tearing down a dead connection or
    /// starting a fresh dial so callers can record ownership even if the refresh
    /// expires mid-flight or the dial fails.
    func connectForSourceRefresh(onStartDial: (() -> Void)? = nil) async -> Bool {
        guard !Task.isCancelled, self.store.hasActiveOwner, self.ageGate.allowsActivity() else { return false }
        switch self.state {
        case .waitingForHome:
            onStartDial?()
            await self.retryNow()
        case .connecting:
            if let connectTask = self.connectTask {
                await connectTask.value
            }
            return !Task.isCancelled && self.activeConnection != nil
        case .error(let error) where !error.isRetryable:
            return false
        case .disconnected, .error:
            // why: retryNow() waits for a dial that was cancelled, so that one wait decides who dials.
            if let connectTask = self.connectTask, !connectTask.isCancelled {
                await connectTask.value
            }
            guard !Task.isCancelled else { return false }
            if case .error(let error) = self.state, !error.isRetryable {
                return false
            }
            if !self.state.isConnected {
                onStartDial?()
                await self.retryNow()
            }
        case .connected:
            guard let attemptEpoch = self.activeAttemptEpoch else { return false }
            let probe = await self.probeConnection(automatic: true)
            guard !Task.isCancelled else { return false }
            if probe?.alive == true && self.activeConnection != nil {
                return true
            }
            if !self.isCurrentAttempt(attemptEpoch), self.activeConnection != nil {
                return true
            }
            if case .connecting = self.state, let connectTask = self.connectTask {
                await connectTask.value
            } else {
                if self.isCurrentAttempt(attemptEpoch), case .connected = self.state {
                    onStartDial?()
                    await self.forceReconnect(reason: .probeFailed, epoch: attemptEpoch, scheduleRetry: false)
                }
                guard !Task.isCancelled else { return false }
                if case .error(let error) = self.state, !error.isRetryable {
                    return false
                }
                if case .connecting = self.state, let connectTask = self.connectTask {
                    await connectTask.value
                } else if !self.state.isConnected {
                    onStartDial?()
                    await self.retryNow()
                }
            }
        }
        return !Task.isCancelled && self.activeConnection != nil
    }

    /// `aheadOfRetry` leaves the armed retry asleep behind this dial instead of retiring it.
    func connect(aheadOfRetry: Bool = false) async {
        // A launch check that stopped or held the app keeps it from reaching the journal at all.
        guard self.ageGate.allowsActivity() else { return }
        if self.connectTask != nil {
            log.info("[solstone-swift] connect() skipped — already in progress")
            return
        }
        switch self.state {
        case .connecting, .connected:
            log.info("[solstone-swift] connect() skipped — already \(self.state)")
            return
        case .disconnected, .waitingForHome, .error:
            break
        }
        if self.store.hasActiveOwner {
            self.ordinaryAdmissionClosed = false
        }

        log.info("[solstone-swift] connect() starting")
        if case .error = self.state {
            self.reconnectCount += 1
            let bucket = self.pendingReconnectReason ?? .other
            self.reconnectReasonCounts[bucket, default: 0] += 1
            self.noteReconnectOccurred()
#if DEBUG && targetEnvironment(simulator)
            self.integrationGateLastReconnectReasonBucket = bucket
#endif
            self.pendingReconnectReason = nil
        }
        self.state = .connecting
        self.diagnosticLog?.append(category: .tunnel, message: AppStrings.ios_presentation_tunnelmanager_n36())
        self.connectionStages = []
        let epoch = self.beginAttempt()
        if aheadOfRetry {
            self.armedRetry?.epoch = epoch
            self.armedRetry?.standsBehindDial = true
        }

        let task = Task { [weak self] in
            guard let self else { return }
            let snap = self.store.snapshot()
            var attemptPairingGen = snap.pairingGeneration
            var attemptMutationGen = snap.accessMutationGeneration
            let permit = self.activeAttemptPermit
            defer {
                if self.isCurrentAttempt(epoch) {
                    self.connectTask = nil
                }
            }
            do {
#if SOLSTONE_SPL2
                if snap.pairing?.isKeyed == true, self.store.isKeyedRevoked {
                    throw TunnelError.revoked
                }
#endif
                let inBackground = self.effectiveScenePhase == .background
                if inBackground != self.lastAppliedTransportInBackground {
                    self.lastAppliedTransportInBackground = inBackground
                    await self.transport.setInBackground(inBackground)
                    guard !Task.isCancelled, self.isCurrentAttempt(epoch) else { return }
                }
#if SOLSTONE_SPL2
                let isKeyedPairing = snap.pairing?.isKeyed == true
#else
                let isKeyedPairing = false
#endif
                if !isKeyedPairing, let pairing = snap.pairing, let migrationCoordinator = self.migrationCoordinator {
                    let expectedPath = self.currentPathStatus.map(self.pathMeaningfulSignature)
                    do {
                        let requiresMigration = try migrationCoordinator.requiresMigrationPreparation(
                            pairing: pairing,
                            ownerID: snap.deviceOwnerID
                        )
                        self.migrationRecoveryState = requiresMigration ? .preparing : nil
                        try await migrationCoordinator.prepareForOrdinaryAdmission(
                            pairing: pairing,
                            pairingGeneration: snap.pairingGeneration,
                            mayContinue: { [weak self] in
                                guard let self,
                                      self.isCurrentAttempt(epoch),
                                      self.store.snapshot().pairingGeneration == snap.pairingGeneration else {
                                    return false
                                }
                                return self.currentPathStatus.map(self.pathMeaningfulSignature) == expectedPath
                            }
                        )
                        self.migrationRecoveryState = nil
                    } catch {
                        self.migrationRecoveryState = DeviceMigrationRecoveryState.diagnosedFailure(error)
                        throw error
                    }
                    guard !Task.isCancelled, self.isCurrentAttempt(epoch) else { return }
                    let migratedSnapshot = self.store.snapshot()
                    guard migratedSnapshot.pairing != nil else {
                        await self.rejectCurrentConnection(epoch: epoch)
                        return
                    }
                    attemptPairingGen = migratedSnapshot.pairingGeneration
                    attemptMutationGen = migratedSnapshot.accessMutationGeneration
                }
                let edgesAtDial = self.backgroundEdges
                let localPort = try await self.connectWithReactiveTokenRefresh(epoch: epoch, permit: permit) { accepted in
                    attemptPairingGen = accepted.pairingGeneration
                    attemptMutationGen = accepted.accessMutationGeneration
                }

                if Task.isCancelled || !self.isCurrentAttempt(epoch) { return }

                let postSnap = self.store.snapshot()
                guard postSnap.pairingGeneration == attemptPairingGen else {
                    await self.rejectCurrentConnection(epoch: epoch)
                    return
                }
                let endpoint = self.endpoint(for: self.transport.connectionMode)
                if endpoint == .remote {
                    guard !postSnap.isLiveRelayDisabled, postSnap.accessMutationGeneration == attemptMutationGen else {
                        await self.rejectCurrentConnection(epoch: epoch)
                        return
                    }
                }

                self.cancelConnectWatchdog()
                await Task.yield()
                guard self.isCurrentAttempt(epoch), !Task.isCancelled else { return }
                let finalSnap = self.store.snapshot()
                guard finalSnap.pairingGeneration == attemptPairingGen,
                      endpoint == .lan || (!finalSnap.isLiveRelayDisabled && finalSnap.accessMutationGeneration == attemptMutationGen) else {
                    await self.rejectCurrentConnection(epoch: epoch)
                    return
                }
                self.archiveAttempt(epoch: epoch, outcome: .connected)
                self.connectionEpoch += 1
                let connectionEpoch = self.connectionEpoch
                self.ordinaryAdmissionClosed = false
#if SOLSTONE_SPL2
                self.connectedPairingGen = finalSnap.pairingGeneration
                self.connectedMutationGen = finalSnap.accessMutationGeneration
#endif
                self.onPortBound(localPort)
                self.state = .connected(localPort: localPort, via: endpoint)
                self.notePortBound(localPort, dialedDuring: edgesAtDial)
                self.recentConnections.open(
                    route: endpoint == .lan
                        ? RecentConnection.directRoute(scope: self.connectedDirectEndpoint?.scope)
                        : "relay",
                    network: self.currentAttemptNetwork,
                    at: Date()
                )
                self.clearBrokerWaitEpisode()
                self.completeStage(.loopback)
                self.appendStage(.connected)
                self.completeStage(.connected)
                // A finished handshake is not the journal answering: under TLS 1.3 this side
                // finishes before the journal has checked its certificate, so the journal can
                // still turn it away. The first probe answer or inbound bytes count as heard.
                self.consecutiveKeepaliveFailures = 0
                self.consecutiveNotEntitled = 0
                self.probeWatchdog.noteConnectionEstablished()
                self.startLivenessProbe(epoch: epoch)
                log.info("[solstone-swift] connected on localhost:\(localPort) via \(endpoint == .lan ? "lan" : "remote")")
                self.diagnosticLog?.append(
                    category: .tunnel,
                    message: endpoint == .lan
                        ? AppStrings.ios_tunnel_connect2_native("\(localPort)")
                        : AppStrings.ios_tunnel_connectedthroughtherelayon("\(localPort)"),
                    detail: self.connectionIdentityDetail(port: localPort, epoch: connectionEpoch)
                )
                if self.ownerConnectSuccessBannerArmed {
                    self.ownerConnectSuccessBannerArmed = false
                    self.diagnosticLog?.append(category: .tunnel, message: AppStrings.ios_presentation_tunnelmanager_n40())
                }
                self.reconnectBackoff.reset()
                self.cancelReconnect()
                let attemptEpoch = epoch
                let connectedDirect = endpoint == .lan ? self.connectedDirectEndpoint : nil
#if SOLSTONE_SPL2
                let skipEndpointRefresh = finalSnap.pairing?.isKeyed == true
#else
                let skipEndpointRefresh = false
#endif
                if !skipEndpointRefresh {
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentAttempt(attemptEpoch) else { return }
#if DEBUG && targetEnvironment(simulator)
                    if self.integrationGateRelayOnlyCandidatePolicy != nil {
                        // why: relay-only gate runs must not repopulate LAN candidates after connect; production refresh still runs below.
                        return
                    }
#endif
                    do {
                        guard let fetched = try await self.endpointCache.refresh(viaLoopbackPort: localPort),
                              self.isCurrentAttempt(attemptEpoch) else { return }
                        await self.adoptJournalAddresses(fetched, keeping: connectedDirect)
                    } catch {
                        log.info("[solstone-swift] journal address refresh failed; keeping the saved addresses")
                    }
                }
                }
            } catch is CancellationError {
                guard self.isCurrentAttempt(epoch) else { return }
                self.cancelConnectWatchdog()
                if !Task.isCancelled, permit.isValid, case .connecting = self.state {
                    self.archiveAttempt(epoch: epoch, outcome: .failed(self.attemptFailure(for: TunnelError.unreachable)))
                    self.state = .error(.unreachable)
                }
                return
            } catch {
                if Task.isCancelled || !self.isCurrentAttempt(epoch) { return }
                self.archiveAttempt(epoch: epoch, outcome: .failed(self.attemptFailure(for: error)))
                self.cancelConnectWatchdog()
                self.clearBrokerWaitEpisode()
                log.error("[solstone-swift] connect() failed: \(String(describing: error), privacy: .public)")
                await self.transport.disconnect()
                await Task.yield()
                guard !Task.isCancelled, self.isCurrentAttempt(epoch) else { return }
                var tunnelError = self.mapTransportError(error)
                // why: the journal's own refusal is final for this certificate and stored with it, so
                // the pairing stays, as it does for `refusalsExhausted`. A later launch then still
                // asks to pair again. Only a new pairing or the owner's unpair replaces it.
                let journalRefused = snap.pairing?.isKeyed != true && (error as? SessionError) == .revoked
                if journalRefused {
                    let current = self.store.snapshot()
                    if current.pairingGeneration != attemptPairingGen
                        || current.accessMutationGeneration != attemptMutationGen {
                        // The refusal was for a credential that has since been replaced.
                        tunnelError = .unreachable
                    }
                } else if tunnelError == .revoked {
                    var shouldSettlePairing = true
#if DEBUG && targetEnvironment(simulator)
                    shouldSettlePairing = self.integrationGateRelayOnlyCandidatePolicy == nil
#endif
                    if shouldSettlePairing {
                        // why: for an ordinary pairing this error means none was found, never that the
                        // journal refused it, so one that is still stored is kept.
                        if snap.pairing?.isKeyed == true {
                            _ = try? await self.store.revokeIfCurrentGeneration(
                                pairingGen: attemptPairingGen,
                                mutationGen: attemptMutationGen,
                                mayPublish: { permit.isValid }
                            )
                            guard !Task.isCancelled, self.isCurrentAttempt(epoch) else { return }
                        }
                        if self.store.snapshot().pairing == nil {
                            await self.endpointCache.wipe()
                            guard !Task.isCancelled, self.isCurrentAttempt(epoch) else { return }
                        } else {
                            // An ordinary pairing, a newer credential revision, or a failed delete.
                            tunnelError = .unreachable
                        }
                    }
                }
                self.failActiveStage()
                self.state = .error(tunnelError)
                self.diagnosticLog?.append(
                    category: .tunnel,
                    severity: .error,
                    message: AppStrings.ios_tunnel_connectionfailed(),
                    detail: tunnelError.userMessage
                )
                guard !Task.isCancelled, self.isCurrentAttempt(epoch) else { return }
                if self.shouldScheduleReconnect(after: error) {
                    self.pendingReconnectReason = .connectFailed
#if DEBUG && targetEnvironment(simulator)
                    self.integrationGateLastReconnectReasonBucket = .connectFailed
#endif
                    self.scheduleReconnect(for: tunnelError, epoch: epoch)
                } else {
                    self.cancelReconnect()
                }
            }
        }
        self.connectTask = task
        self.connectWatchdogTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.connectDeadline)
            guard !Task.isCancelled else { return }
            guard self.isCurrentAttempt(epoch) else { return }
            guard case .connecting = self.state else { return }
            self.archiveAttempt(epoch: epoch, outcome: .deadline)
            self.connectTask?.cancel()
            await self.transport.disconnect()
            guard self.isCurrentAttempt(epoch), case .connecting = self.state else { return }
            self.failActiveStage()
            self.state = .error(.unreachable)
            self.diagnosticLog?.append(category: .tunnel, severity: .warning, message: AppStrings.ios_presentation_tunnelmanager_n43(), detail: nil)
            self.pendingReconnectReason = .watchdogTimeout
            self.scheduleReconnect(for: .unreachable, epoch: epoch)
        }
        await task.value
    }

    private func rejectCurrentConnection(epoch: UInt64) async {
        guard self.isCurrentAttempt(epoch) else { return }
        self.archiveAttempt(epoch: epoch, outcome: .failed(.rejected))
        self.cancelConnectWatchdog()
        await self.transport.disconnect()
        guard self.isCurrentAttempt(epoch) else { return }
        self.failActiveStage()
        self.state = .error(.unreachable)
    }

    private func connectWithReactiveTokenRefresh(
        epoch: UInt64,
        permit: PairingMutationPermit,
        onPrepared: (PairingCredentialSnapshot) -> Void
    ) async throws -> Int {
        var didAuthRefresh = false
        var retryPairing: StoredPairing?
        while true {
            guard permit.isValid, !Task.isCancelled, self.isCurrentAttempt(epoch) else { throw CancellationError() }
            do {
                return try await self.connectTransportOnce(pairingOverride: retryPairing, epoch: epoch, permit: permit, onPrepared: onPrepared)
            } catch SessionError.authRefreshRequired {
                // why: only the relay's own rejection is refreshed. A revoked session is the paired
                // journal's verified access-denied, so it goes straight to the revoked handling.
                guard !didAuthRefresh else {
                    // why: a relay challenge is always retryable. One refresh per attempt, then the backoff.
                    throw SessionError.unreachable
                }
                didAuthRefresh = true
                guard permit.isValid, self.isCurrentAttempt(epoch) else { throw CancellationError() }
                await self.transport.disconnect()
                guard permit.isValid, self.isCurrentAttempt(epoch) else { throw CancellationError() }
                let refresh = await self.refreshAfterAuthChallenge(permit: permit)
                guard permit.isValid, self.isCurrentAttempt(epoch) else { throw CancellationError() }
                switch refresh {
                case .retry(let updated):
                    retryPairing = updated
                    continue
                case .noPairing:
                    throw TunnelError.revoked
                case .unreachable:
                    throw SessionError.unreachable
                }
            }
        }
    }

    private func connectTransportOnce(
        pairingOverride: StoredPairing? = nil,
        epoch: UInt64,
        permit: PairingMutationPermit,
        onPrepared: (PairingCredentialSnapshot) -> Void
    ) async throws -> Int {
        // why: the auth-refresh re-dial runs a second race in the same attempt epoch; a fresh
        // dial generation keeps a late event from the first race off the second race's map.
        self.currentDialGeneration &+= 1
        let dialGeneration = self.currentDialGeneration
        self.openAttempt?.heardBeforeRedial = self.heardCandidates()
        self.openAttempt?.candidateTelemetryTotalBeforeRedial = self.candidateTelemetryTotal
        self.candidateTelemetry = [:]
        self.candidateTelemetryTotal = 0
        self.candidateEndpointByOrdinal = [:]
        self.telemetryCompleteness = .unavailable
        self.lastFailedDial = nil
        self.connectedAddress = nil
        self.connectedDirectEndpoint = nil
        self.appendStage(.prepareCandidates)
        let pairingForIdentity: StoredPairing
        if let pairingOverride {
            pairingForIdentity = pairingOverride
        } else if let pairing = try self.loadPairing() {
            pairingForIdentity = pairing
        } else {
            throw TunnelError.revoked
        }
        self.updateJournalFingerprint(from: pairingForIdentity)
        self.dialedPairingIdentity = journalVersionMetadataIdentity(for: pairingForIdentity)
        let unknownJournalPairingKey = Self.unknownJournalPairingKey(for: pairingForIdentity)
        // why: with no active owner this device's pairing is between owners. What was seen against
        // the journal it last expected stands until one takes over.
        if self.store.hasActiveOwner {
            self.adoptUnknownJournalPairingKey(unknownJournalPairingKey)
        }
        let (candidates, prepared) = try await self.candidateList(pairingOverride: pairingOverride, permit: permit)
        guard permit.isValid, !Task.isCancelled, self.isCurrentAttempt(epoch) else { throw CancellationError() }
        self.dropUnknownJournalRowsNotIn(candidates)
        onPrepared(prepared)
        self.completeStage(.prepareCandidates, detail: Self.candidateCountDetail(candidates.count))
        self.candidateEndpointByOrdinal = Dictionary(
            uniqueKeysWithValues: CandidateOrdering.sorted(candidates, preferredEndpoint: nil).enumerated().map { ($0.offset, $0.element) }
        )

        if self.openAttempt?.epoch == epoch {
            self.openAttempt?.dialedCount = Self.dialedCount(for: candidates)
            self.openAttempt?.dialCount += 1
            self.openAttempt?.dialStartedAt = Date()
            self.openAttempt?.heardBeforeRedial = nil
            self.openAttempt?.candidateTelemetryTotalBeforeRedial = nil
        }
        return try await self.transport.connect(
            candidates: candidates,
            onDisconnect: { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.isCurrentAttempt(epoch) else { return }
                    if case .inboundClosed(let fault) = (error as? SessionError) {
                        self.inboundClosedFaultCounts[fault ?? "<unspecified>", default: 0] += 1
                    }
                    if let sessionError = error as? SessionError,
                       sessionError == .directKeepaliveMissed || sessionError == .relayKeepaliveMissed {
                        await self.forceReconnect(
                            reason: .keepaliveMissed,
                            epoch: epoch,
                            detailSuffix: sessionError == .directKeepaliveMissed ? "scope=direct" : "scope=relay"
                        )
                    } else {
                        let detailSuffix: String?
                        if case .inboundClosed(let fault) = error as? SessionError {
                            detailSuffix = "fault=\(fault ?? "<unspecified>")"
                        } else {
                            detailSuffix = nil
                        }
                        await self.forceReconnect(
                            reason: .transportClosed(error.map { self.mapTransportError($0) } ?? .muxTeardown),
                            epoch: epoch,
                            detailSuffix: detailSuffix
                        )
                    }
                }
            },
            onStageChange: { [weak self] event in
                Task { @MainActor [weak self] in
                    // why: a sighting belongs to the pairing it was seen against, so it isn't held
                    // to the attempt. A re-race can retire the attempt before its sighting lands.
                    if case .unknownJournal(let sighting) = event {
                        self?.noteUnknownJournal(sighting, pairingKey: unknownJournalPairingKey)
                        return
                    }
                    guard let self, self.isCurrentAttempt(epoch) else { return }
                    self.handleStageChange(event, epoch: epoch, dialGeneration: dialGeneration)
                }
            }
        )
    }

    private func updateJournalFingerprint(from pairing: StoredPairing) {
        let digest = SHA256.hash(data: Data(pairing.instanceID.utf8))
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined().prefix(12)
        let value = String(fingerprint)
        if self.journalFingerprint != value {
            self.journalFingerprint = value
            self.latestListenerObservation = nil
            self.latestStartedProbeSequenceByEpoch = [:]
        }
    }

    private func refreshAfterAuthChallenge(permit: PairingMutationPermit) async -> ReactiveTokenRefreshDecision {
        let snap = self.store.snapshot()
        guard let pairing = snap.pairing else {
            return .noPairing
        }

        let capturedPairingGen = snap.pairingGeneration
        let capturedMutationGen = snap.accessMutationGeneration
        let refresh = await self.deviceTokenRefresher.refreshNow(pairing: pairing)
        guard permit.isValid, self.store.snapshot().pairingGeneration == capturedPairingGen else { return .unreachable }
        switch refresh {
        case .refreshed(let updated):
            let persisted = (try? await self.store.persistRefreshedPairing(updated, pairingGen: capturedPairingGen, mutationGen: capturedMutationGen, mayPublish: { permit.isValid })) ?? false
            if persisted {
                return .retry(updated)
            } else {
                let postSnap = self.store.snapshot()
                if let currentPairing = postSnap.pairing {
                    return .retry(currentPairing)
                } else {
                    return .unreachable
                }
            }
        case .notNeeded:
            // nothing-to-refresh (the reloaded pairing has no relay enrollment) must
            // never destroy the pairing — unreachable, not revoked.
            return .unreachable
        case .transientFailure:
            return .unreachable
        case .definitiveAuthFailure:
            let postSnap = self.store.snapshot()
            if postSnap.pairingGeneration != capturedPairingGen || postSnap.accessMutationGeneration != capturedMutationGen {
                if let currentPairing = postSnap.pairing {
                    return .retry(currentPairing)
                } else {
                    return .unreachable
                }
            }
            // why: the relay speaks only for reach through the relay. The pairing is the journal's to
            // end, so it stays, and a connection at a saved address can bring new relay access.
            return .unreachable
        }
    }

    func disconnect(reason: DisconnectReason) async {
        let reconnecting = self.pairingReconnectTask
        reconnecting?.cancel()
        await self.disconnectCurrentTransport(reason: reason)
    }

    private func disconnectCurrentTransport(reason: DisconnectReason) async {
        self.archiveAttempt(epoch: self.activeAttemptEpoch, outcome: .cancelled(by: reason))
        self.recentConnections.close(reason: reason.rawValue, lastHeardAt: self.lastHeardAt, at: Date())
        let active = self.activeConnection
        self.closeOrdinaryAdmission()
        self.cancelReconnect()
        self.cancelConnectWatchdog()
        self.clearBrokerWaitEpisode()
        self.stopLivenessProbe()
        self.state = .disconnected
        self.lastHeardAt = nil
        self.consecutiveKeepaliveFailures = 0
        self.consecutiveNotEntitled = 0
        self.reconnectCount = 0
        self.reconnectReasonCounts = [:]
        self.inboundClosedFaultCounts = [:]
        self.reconnectOccurredAt = []
        self.pendingReconnectReason = nil
        self.journalFingerprint = nil
        self.dialedPairingIdentity = nil
        self.latestListenerObservation = nil
        self.latestStartedProbeSequenceByEpoch = [:]
#if DEBUG && targetEnvironment(simulator)
        self.integrationGateLastReconnectReasonBucket = nil
        self.integrationGateLastTransportStage = nil
#endif
        self.connectionStages = []
        self.lastFailedDial = nil
        self.connectedAddress = nil
        self.connectedDirectEndpoint = nil
        let connecting = self.connectTask
        connecting?.cancel()
        self.connectTask = nil
        self.retireAttempt()
        await self.transport.disconnect()
        self.diagnosticLog?.append(
            category: .tunnel,
            message: AppStrings.ios_tunnel_disconnected(),
            detail: AppStrings.ios_tunnel_disconnecteddetail(
                self.connectionIdentityDetail(port: active?.port, epoch: active?.epoch),
                reason.rawValue
            )
        )
    }

    func reconnectAfterPairingChange() async {
        if let task = self.pairingReconnectTask {
            await task.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.disconnectCurrentTransport(reason: .pairingChanged)
            self.clearConnectionHistory()
            guard !Task.isCancelled, (try? self.loadPairing()) != nil else { return }
            await self.connect()
        }
        self.pairingReconnectTask = task
        await task.value
        self.pairingReconnectTask = nil
    }

    func cancelConnect(reason: DisconnectReason) {
        self.archiveAttempt(epoch: self.activeAttemptEpoch, outcome: .cancelled(by: reason))
        self.cancelConnectWatchdog()
        self.clearBrokerWaitEpisode()
        self.stopLivenessProbe()
        self.connectTask?.cancel()
        self.connectTask = nil
        self.retireAttempt()
        if case .connecting = self.state {
            self.state = .disconnected
        }
        if case .waitingForHome = self.state {
            self.state = .disconnected
        }
    }

    func retryNow() async {
        self.cancelReconnect()
        self.reconnectBackoff.reset()
        self.consecutiveNotEntitled = 0
        if case .waitingForHome = self.state {
            await self.redriveFromWaitingForHome(reason: .manual)
            return
        }
        if let closing = self.connectTask, closing.isCancelled {
            // why: connect() skips while a dial the watchdog ended is still closing, and the armed
            // retry is already gone. A caller that is cancelled meanwhile still owes that dial.
            let epoch = self.activeAttemptEpoch
            await closing.value
            guard self.activeAttemptEpoch == epoch else {
                // The app disconnected, or another dial went first. That one keeps its own backoff,
                // and a source refresh needs its result.
                if case .connecting = self.state { await self.connectTask?.value }
                return
            }
            // The pairing or a background grant can go during the wait. connect() checks the age gate.
            // why: the owner ID goes as soon as a removal begins, before the pairing does. Not
            // hasActiveOwner, which is also false when a dial ends while saving its first admission.
            guard self.store.snapshot().deviceOwnerID != nil,
                  self.effectiveScenePhase != .background || self.isBackgroundAutoReconnectAllowed() else { return }
            // A path change can have armed a retry meanwhile. This dial replaces it.
            self.cancelReconnect()
            self.reconnectBackoff.reset()
        }
        await self.connect()
    }

    /// The owner opened the journal. Dials now if a retry is asleep, and leaves a dial that is
    /// already running to finish. Unlike `retryNow()` it keeps the backoff and the not-entitled
    /// count. The retry stays asleep behind the dial, so if the dial fails first the retry is still
    /// due when it was. A dial still running at that time takes the retry's place, and a later
    /// failure backs off as usual.
    func wakeForOpen() async {
        guard let retry = self.takeSleepingRetry() else { return }
        log.notice("[solstone-swift] open woke a sleeping retry due in \(max(Self.milliseconds(for: self.clock.monotonicNow().duration(to: retry.dueAt)), 0), privacy: .public) ms")
        await self.connect(aheadOfRetry: true)
    }

    /// The journal page on screen has a read that can't get through. Joins a dial already under
    /// way, wakes one sleeping retry, or has a connection that still looks fine checked now
    /// instead of at its next turn. It shares the limits of an open, and never drops a connection
    /// itself, since a transfer may be using it. True if something is being done.
    func wakeForPage() -> Bool {
        guard self.ageGate.allowsActivity(),
              self.effectiveScenePhase == .active,
              self.isNetworkSatisfied != false else { return false }
        if self.activeConnection != nil {
            guard self.takeOpenWake() else { return false }
            self.resumeForegroundProbe()
            return true
        }
        if self.connectTask != nil { return true }
        guard let retry = self.takeSleepingRetry() else { return false }
        log.notice("[solstone-swift] a blocked page woke a sleeping retry")
        Task {
            // The retry may have fired, or the app may have left, before this could begin.
            guard self.armedRetry?.dueAt == retry.dueAt, self.connectTask == nil, self.retryTask != nil,
                  self.effectiveScenePhase == .active else { return }
            await self.connect(aheadOfRetry: true)
        }
        return true
    }

    /// The retry now asleep, if it may be woken. Counts against the limits.
    private func takeSleepingRetry() -> ArmedRetry? {
        guard self.ageGate.allowsActivity(),
              // why: a tap can still be queued when the app stops being active; the retry covers it.
              self.effectiveScenePhase == .active,
              self.isNetworkSatisfied != false,
              self.connectTask == nil,
              self.retryTask != nil,
              let retry = self.armedRetry,
              self.isArmedRetryCurrent else { return nil }
        switch self.state {
        case .disconnected:
            break
        case .error(let error) where error.isRetryable:
            break
        case .connecting, .waitingForHome, .connected, .error:
            return nil
        }
        return self.takeOpenWake() ? retry : nil
    }

    private func takeOpenWake() -> Bool {
        let now = self.clock.monotonicNow()
        self.recentOpenWakes.removeAll { $0.duration(to: now) >= openWakeWindow }
        if let last = self.recentOpenWakes.last, last.duration(to: now) < openWakeSpacing { return false }
        guard self.recentOpenWakes.count < openWakeLimit else { return false }
        self.recentOpenWakes.append(now)
        return true
    }

    func redriveFromWaitingForHome(reason: RedriveTrigger) async {
        guard case .waitingForHome = self.state else { return }
        if let waitingRedriveTask {
            await waitingRedriveTask.value
            return
        }
        self.nextWaitingRedriveID &+= 1
        let redriveID = self.nextWaitingRedriveID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performWaitingRedrive(reason: reason, redriveID: redriveID)
        }
        self.waitingRedriveTask = task
        self.waitingRedriveID = redriveID
        await task.value
    }

    private func canRedriveWaitingForHome(for reason: RedriveTrigger) -> Bool {
        if self.effectiveScenePhase == .active {
            return true
        }
        switch reason {
        case .manual, .networkChanged:
            return self.isBackgroundAutoReconnectAllowed()
        case .foreground, .cadence:
            return false
        }
    }

    private func performWaitingRedrive(reason: RedriveTrigger, redriveID: UInt64) async {
        defer {
            if self.waitingRedriveID == redriveID {
                self.waitingRedriveTask = nil
                self.waitingRedriveID = nil
            }
        }
        guard case .waitingForHome = self.state else { return }
        guard self.canRedriveWaitingForHome(for: reason) else { return }
        self.archiveAttempt(epoch: self.activeAttemptEpoch, outcome: .cancelled(by: .rerace))
        self.cancelBrokerWaitCadence()
        self.cancelStage(.raceCandidates)
        self.markUnfinishedCandidates(.rerace)
        self.brokerWaitEpisode?.reraceCount += 1
        let stalled = self.connectTask
        self.connectTask = nil
        self.retireAttempt()
        stalled?.cancel()
        await self.transport.disconnect()
        await stalled?.value
        guard case .waitingForHome = self.state, self.canRedriveWaitingForHome(for: reason) else { return }
        self.diagnosticLog?.append(category: .tunnel, message: AppStrings.ios_presentation_tunnelmanager_n49(), detail: reason.label)
        self.consecutiveNotEntitled = 0
        await self.connect()
    }

    func armOwnerConnectSuccessBanner() {
        self.ownerConnectSuccessBannerArmed = true
    }

#if DEBUG
    var ownerConnectSuccessBannerArmedForTesting: Bool {
        self.ownerConnectSuccessBannerArmed
    }

    // Integration tests use this to bypass real tunnel startup.
    func forceConnected(port: Int, via: ConnectionEndpoint) {
        if self.activeAttemptEpoch == nil {
            _ = self.beginAttempt()
        }
        self.connectionEpoch += 1
        self.ordinaryAdmissionClosed = false
        self.state = .connected(localPort: port, via: via)
        self.notePortBound(port, dialedDuring: self.backgroundEdges)
        // Forced connections run no probe; treat them as answering for as long as they last.
        self.lastHeardAt = .distantFuture
    }

    func forceDisconnectedForUITest() {
        self.state = .disconnected
    }

    func forceRefusedForTesting() {
        self.state = .error(.revoked)
    }

    /// One sighting that claimed a jid at a direct address, and one through the relay that claimed nothing.
    func seedUnknownJournalsForUITest() {
        let pairingKey = "ui-test"
        self.adoptUnknownJournalPairingKey(pairingKey)
        self.noteUnknownJournal(
            UnknownJournalSighting(
                dialled: .lanDirect(host: "192.168.4.63", port: 7657),
                claimedJournalID: "0190f3a2-7c4e-7d21-9b3f-5e8a1c2d4f60"
            ),
            pairingKey: pairingKey
        )
        self.noteUnknownJournal(
            UnknownJournalSighting(dialled: .relay(endpoint: URL(string: "wss://relay.example.com")!), claimedJournalID: nil),
            pairingKey: pairingKey
        )
    }

    func forceNetworkStatus(isSatisfied: Bool, isWiFi: Bool) {
        self.currentPathStatus = NetworkPathStatus(
            isSatisfied: isSatisfied,
            isWiFi: isWiFi,
            isCellular: !isWiFi,
            isExpensive: false,
            isConstrained: false
        )
        self.isNetworkSatisfied = isSatisfied
        self.currentInterfaceIsWiFi = isWiFi
    }
#endif

    func cancelReconnect() {
        self.retryTask?.cancel()
        self.retryTask = nil
        self.reconnectCountdown = nil
    }

    private func cancelConnectWatchdog() {
        self.connectWatchdogTask?.cancel()
        self.connectWatchdogTask = nil
    }

    private func armBrokerWaitCadence() {
        guard self.effectiveScenePhase == .active,
              self.brokerWaitEpisode?.pausedBecauseInactive == false,
              self.brokerWaitCadenceTask == nil
        else { return }
        let deadline = self.clock.monotonicNow() + brokerWaitCadence
        self.brokerWaitEpisode?.nextCadenceDeadline = deadline
        self.brokerWaitCadenceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.clock.sleep(for: brokerWaitCadence)
            guard !Task.isCancelled, self.effectiveScenePhase == .active else { return }
            self.brokerWaitCadenceTask = nil
            await self.redriveFromWaitingForHome(reason: .cadence)
        }
    }

    private func cancelBrokerWaitCadence() {
        self.brokerWaitCadenceTask?.cancel()
        self.brokerWaitCadenceTask = nil
        self.brokerWaitEpisode?.nextCadenceDeadline = nil
    }

    private func startLivenessProbe(epoch: UInt64, firstProbeAfter: Duration? = nil) {
        self.stopLivenessProbe()
        self.livenessProbeEpoch = epoch
        self.lastProbeAlive = nil
        let healthyProbeInterval = self.healthyProbeInterval
        self.livenessProbeTask = Task { @MainActor [weak self] in
            var nextProbeInterval = firstProbeAfter ?? healthyProbeInterval
            while !Task.isCancelled {
                guard let self else {
                    return
                }
                let interval = nextProbeInterval
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else {
                    return
                }
                guard self.isCurrentAttempt(epoch) else {
                    return
                }
                guard case .connected = self.state else {
                    return
                }
                guard let connection = self.activeConnection else { return }
                let observationStart = self.clock.monotonicNow()
                let inboundBeforeProbe = await self.transport.inboundActivitySnapshot()
                guard !Task.isCancelled, self.isCurrentAttempt(epoch),
                      self.activeConnection?.epoch == connection.epoch else { return }
                let result = await self.probeConnection(automatic: true)
                guard let result else {
                    return
                }
                guard self.isCurrentAttempt(epoch) else {
                    return
                }
                let successBeforeSnapshot = self.lastSuccessfulProbe
                let inboundAfterProbe = await self.transport.inboundActivitySnapshot()
                guard !Task.isCancelled, self.isCurrentAttempt(epoch),
                      self.activeConnection?.epoch == connection.epoch else { return }
                let verified = result.alive || self.lastSuccessfulProbe != successBeforeSnapshot
                let inboundAdvanced = inboundAfterProbe > inboundBeforeProbe
                // The counter has no timestamp and an unavailable snapshot reads as zero.
                // Don't date an early read at the end of a long wait.
                if !verified, inboundAdvanced, inboundBeforeProbe != 0,
                   observationStart.duration(to: self.clock.monotonicNow()) <= .seconds(6) {
                    self.noteJournalHeard()
                }
                let activeLocalTransfers = self.activeLocalTransferCountProvider()
                let verdict = self.probeWatchdog.evaluate(
                    probeSucceeded: verified,
                    inboundAdvanced: inboundAdvanced,
                    activeLocalTransfers: activeLocalTransfers
                )
                nextProbeInterval = self.effectiveScenePhase == .background && verdict.health == .healthy
                    ? self.backgroundProbeInterval
                    : verdict.nextInterval

                if verdict.action == .reconnect {
                    if !verified, !inboundAdvanced, activeLocalTransfers > 0 {
                        let active = self.activeConnection
                        self.diagnosticLog?.append(
                            category: .tunnel,
                            severity: .warning,
                            message: AppStrings.ios_tunnel_startlivenessprobe2(),
                            detail: AppStrings.ios_tunnel_startlivenessprobe("\(activeLocalTransfers)", "\(self.connectionIdentityDetail(port: active?.port, epoch: active?.epoch))")
                        )
                    }
                    await self.forceReconnect(reason: .probeFailed, epoch: epoch)
                    return
                }
            }
        }
    }

    private func stopLivenessProbe() {
        self.livenessProbeTask?.cancel()
        self.livenessProbeTask = nil
        self.livenessProbeEpoch = nil
    }

    /// Back from the background, the probe may be most of a background interval from its next
    /// run. Probe now, then at the usual cadence.
    private func resumeForegroundProbe() {
        guard self.livenessProbeTask != nil, let epoch = self.livenessProbeEpoch,
              self.isCurrentAttempt(epoch), case .connected = self.state else { return }
        self.startLivenessProbe(epoch: epoch, firstProbeAfter: .zero)
    }

    private func forceReconnect(
        reason: ReconnectReason,
        epoch: UInt64? = nil,
        detailSuffix: String? = nil,
        scheduleRetry: Bool = true
    ) async {
        if let epoch {
            guard self.isCurrentAttempt(epoch) else { return }
        }
        guard case .connected = self.state else { return }
#if SOLSTONE_SPL2
        guard !self.keyedRevocationInFlight else { return }
#endif
        self.recentConnections.close(reason: reason.bucket.rawValue, lastHeardAt: self.lastHeardAt, at: Date())
        let effectiveEpoch = epoch ?? self.activeAttemptEpoch
        let active = self.activeConnection
        let tunnelError = reason.tunnelError
        var detail = "\(reason.logLabel) \(self.connectionIdentityDetail(port: active?.port, epoch: active?.epoch))"
        if let detailSuffix {
            detail += " \(detailSuffix)"
        }
        if self.effectiveScenePhase == .background && !self.isBackgroundAutoReconnectAllowed() && tunnelError.isRetryable {
            log.info("[solstone-swift] background quiesce: \(reason.logLabel, privacy: .public)")
            self.diagnosticLog?.append(
                category: .tunnel,
                message: AppStrings.ios_tunnel_disconnected(),
                detail: "background quiesce: \(detail)"
            )
            self.cancelConnectWatchdog()
            self.cancelReconnect()
            self.clearBrokerWaitEpisode()
            self.stopLivenessProbe()
            self.stopNetworkMonitoring()
            self.connectTask?.cancel()
            self.connectTask = nil
            self.state = .disconnected
            self.lastHeardAt = nil
            self.consecutiveKeepaliveFailures = 0
            self.consecutiveNotEntitled = 0
            self.pendingReconnectReason = nil
            self.connectionStages = []
            self.retireAttempt()
            await self.transport.disconnect()
            return
        }
        self.pendingReconnectReason = reason.bucket
#if DEBUG && targetEnvironment(simulator)
        self.integrationGateLastReconnectReasonBucket = reason.bucket
#endif
        log.error("[solstone-swift] forcing reconnect: \(reason.logLabel, privacy: .public)")
        self.diagnosticLog?.append(
            category: .tunnel,
            severity: .warning,
            message: AppStrings.ios_tunnel_forcereconnect(),
            detail: detail
        )
        self.cancelConnectWatchdog()
        self.cancelReconnect()
        self.stopLivenessProbe()
        self.connectTask?.cancel()
        self.connectTask = nil
#if SOLSTONE_SPL2
        if tunnelError == .revoked, self.store.snapshot().pairing?.isKeyed == true {
            self.keyedRevocationInFlight = true
            defer { self.keyedRevocationInFlight = false }
            let snap = self.store.snapshot()
            let pairingGen = self.connectedPairingGen ?? snap.pairingGeneration
            let mutationGen = self.connectedMutationGen ?? snap.accessMutationGeneration
            self.lastHeardAt = nil
            self.closeOrdinaryAdmission()
            await self.transport.disconnect()
            if let effectiveEpoch, !self.isCurrentAttempt(effectiveEpoch) { return }
            let permit = self.activeAttemptPermit
            _ = try? await self.store.revokeIfCurrentGeneration(
                pairingGen: pairingGen,
                mutationGen: mutationGen,
                mayPublish: { permit.isValid }
            )
            if let effectiveEpoch, !self.isCurrentAttempt(effectiveEpoch) { return }
            if self.store.snapshot().pairing == nil {
                await self.endpointCache.wipe()
                if let effectiveEpoch, !self.isCurrentAttempt(effectiveEpoch) { return }
                self.cancelReconnect()
                self.state = .error(.revoked)
            } else {
                self.state = .error(.unreachable)
                if scheduleRetry {
                    self.scheduleReconnect(for: .unreachable, epoch: effectiveEpoch)
                }
            }
            return
        }
#endif
        self.state = .error(tunnelError)
        self.lastHeardAt = nil
        await self.transport.disconnect()
        if let effectiveEpoch, !self.isCurrentAttempt(effectiveEpoch) { return }
        guard scheduleRetry else { return }
        self.scheduleReconnect(for: tunnelError, epoch: effectiveEpoch)
    }

    var isNetworkMonitoring: Bool {
        self.pathMonitor.isMonitoring
    }

    func startNetworkMonitoring() {
        self.pathMonitor.start { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previousBucket = self.currentPathStatus.map(self.pathInterfaceBucket)
                self.applyPathStatus(status)
                let detail = self.pathStatusDetail(status)
                log.debug("[solstone-swift] path changed: \(detail, privacy: .public)")
                let signature = self.pathMeaningfulSignature(status)
                let pathChanged = signature != self.lastEmittedPathSignature
                // why: a path update is not a failed attempt. With a retry already armed, only a
                // real path change re-arms it, and then on the delay it already earned.
                let rearmsReconnect = self.retryTask == nil || pathChanged
                if pathChanged {
                    self.lastEmittedPathSignature = signature
                }
                if signature != self.lastLoggedPathSignature {
                    self.lastLoggedPathSignature = signature
                    self.diagnosticLog?.append(
                        category: .tunnel,
                        message: AppStrings.ios_tunnel_pathchanged(),
                        detail: detail
                    )
                }
                let allowBackgroundAutoReconnect = self.effectiveScenePhase != .background || self.isBackgroundAutoReconnectAllowed()
                switch self.state {
                case .connected:
                    if status.isSatisfied,
                       let previousBucket,
                       previousBucket != self.pathInterfaceBucket(status) {
                        await self.forceReconnect(reason: .pathChanged, epoch: self.activeAttemptEpoch)
                    }
                case .error(let error) where error.isRetryable:
                    if status.isSatisfied {
                        self.consecutiveNotEntitled = 0
                    }
                    if status.isSatisfied, rearmsReconnect, allowBackgroundAutoReconnect {
                        if self.pendingReconnectReason == nil {
                            self.pendingReconnectReason = .pathRestore
#if DEBUG && targetEnvironment(simulator)
                            self.integrationGateLastReconnectReasonBucket = .pathRestore
#endif
                        }
                        self.scheduleReconnect(for: error, advancingBackoff: self.retryTask == nil)
                    }
                case .disconnected:
                    if status.isSatisfied, rearmsReconnect, allowBackgroundAutoReconnect {
                        self.scheduleReconnect(for: .muxTeardown, advancingBackoff: self.retryTask == nil)
                    }
                case .connecting, .error:
                    break
                case .waitingForHome:
                    let baseline = self.redriveBaselineSignature
                    self.redriveBaselineSignature = signature
                    if signature.isSatisfied,
                       baseline?.isSatisfied != true || signature.interface != baseline?.interface {
                        await self.redriveFromWaitingForHome(reason: .networkChanged)
                    }
                }
            }
        }
    }

    func stopNetworkMonitoring() {
        self.pathMonitor.stop()
        self.currentPathStatus = nil
        self.isNetworkSatisfied = nil
        self.currentInterfaceIsWiFi = nil
        self.lastEmittedPathSignature = nil
    }

    /// Something from the journal arrived on the current connection.
    func noteJournalHeard() {
        guard case .connected = self.state else { return }
        self.lastHeardAt = Date()
    }

    /// A port bound by a dial that ran entirely in front is ours. If the app was away for any of
    /// it, the listener may be gone already, so look first.
    private func notePortBound(_ port: Int, dialedDuring edges: UInt64) {
        self.portSeenDuring = nil
        guard self.effectiveScenePhase != .background else { return }
        if edges == self.backgroundEdges {
            self.portSeenDuring = edges
            self.onPortHeld(port)
        } else {
            Task { _ = await self.stillHoldsPort(port) }
        }
    }

    /// iOS may take the listener from a suspended app, and another app may then hold its port. So
    /// after any time in the background the port counts as ours only once it is seen to be.
    private func stillHoldsPort(_ port: Int) async -> Bool {
        guard let epoch = self.activeConnection?.epoch else { return false }
        for _ in 0..<3 {
            let edges = self.backgroundEdges
            if self.portSeenDuring == edges { return true }
            let began = ContinuousClock.now
            // A busy device can miss a listener that is still there, and giving it up ends every
            // transfer on it. So it is lost only if a second look doesn't find it either.
            var isServed = await self.transport.servesLoopbackPort(port)
            if !isServed { isServed = await self.transport.servesLoopbackPort(port) }
            guard isServed else {
                log.notice("[solstone-swift] the loopback port is no longer this app's")
                return false
            }
            guard self.activeConnection?.epoch == epoch else { return false }
            // The answer is from before the app last left or came back. Coming back to a suspended
            // app can run this before the scene phase changes, but then far too long has passed.
            guard self.backgroundEdges == edges, began.duration(to: .now) < .seconds(1) else { continue }
            // In the background it can be suspended again at any time, so there it is asked anew.
            if self.effectiveScenePhase != .background {
                self.portSeenDuring = edges
                self.onPortHeld(port)
            }
            return true
        }
        return false
    }

    func probeConnection(automatic: Bool = false) async -> (alive: Bool, latency: Duration)? {
        guard let active = self.activeConnection else { return nil }
        let localPort = active.port
        guard let attemptEpoch = self.activeAttemptEpoch else { return nil }
        let fingerprint = self.journalFingerprint
        self.latestProbeSequence &+= 1
        let successAtStart = self.lastSuccessfulProbe
        let probeSequence = self.latestProbeSequence
        self.latestStartedProbeSequenceByEpoch[attemptEpoch] = probeSequence
        let start = self.clock.monotonicNow()
        // Overlapping checks can finish in either order. Count from the first
        // unanswered check, including time spent verifying the listener.
        if automatic, self.uploadProbeDeadline == nil {
            self.uploadProbeDeadline = start + KeepalivePolicy().deferralLimit
        }
        func stillCurrent() -> Bool {
            !Task.isCancelled && self.isCurrentAttempt(attemptEpoch)
                && self.activeConnection?.epoch == active.epoch && self.journalFingerprint == fingerprint
        }
        enum ProbeDetail {
            case httpStatus(Int)
            case nonHTTP
            case error(Error)
            case unavailable
            case portLost

            func render() -> String {
                switch self {
                case .httpStatus(let code):
                    AppStrings.ios_tunnel_detail4("\(code)")
                case .nonHTTP:
                    AppStrings.ios_tunnel_detail3()
                case .error(let error):
                    // The whole error can name the address that was asked for.
                    AppStrings.ios_tunnel_detail2("\((error as NSError).domain) \((error as NSError).code)")
                case .unavailable, .portLost:
                    AppStrings.ios_tunnel_detail()
                }
            }
        }

        let alive: Bool
        let probeDetail: ProbeDetail
        var listenerGeneration: Int?
        // The probe carries the capability, so it may only go to a listener of ours.
        let holdsPort = await self.stillHoldsPort(localPort)
        guard stillCurrent() else { return nil }
        if !holdsPort {
            alive = false
            probeDetail = .portLost
        } else if let url = self.probeURLBuilder(localPort) {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 6
            do {
                let reply: LoopbackGuard.Reply
                do {
                    reply = try await self.loopback.send(request, in: self.probeSession)
                } catch let error as URLError where error.code == .timedOut && automatic {
                    // The status request can sit behind a full upload window. Ask once
                    // more within the same allowance across all callers. Only an actual
                    // answer or a new connection can start a fresh allowance.
                    guard stillCurrent(), self.lastSuccessfulProbe == successAtStart,
                          self.activeLocalTransferCountProvider() > 0 else { throw error }
                    guard let limit = self.uploadProbeDeadline, self.clock.monotonicNow() < limit else { throw error }
                    let held = await self.stillHoldsPort(localPort)
                    guard stillCurrent() else { return nil }
                    guard held else { throw URLError(.cannotConnectToHost) }
                    guard self.lastSuccessfulProbe == successAtStart,
                          self.activeLocalTransferCountProvider() > 0,
                          let deadline = self.uploadProbeDeadline else { throw error }
                    let remaining = self.clock.monotonicNow().duration(to: deadline)
                    guard remaining > .zero else { throw error }
                    request.timeoutInterval = remaining / .seconds(1)
                    log.notice("[solstone-swift] retrying timed-out status check during upload")
                    reply = try await self.loopback.send(request, in: self.probeSession)
                }
                let (data, response) = (reply.data, reply.response)
                if let http = response as? HTTPURLResponse {
                    alive = 200..<300 ~= http.statusCode
                    probeDetail = .httpStatus(http.statusCode)
                    if alive,
                       let payload = try? JSONDecoder().decode(NetworkStatusPayload.self, from: data),
                       let generation = payload.relayListenGeneration,
                       generation >= 0 {
                        listenerGeneration = generation
                    }
                } else {
                    alive = false
                    probeDetail = .nonHTTP
                }
            } catch {
                alive = false
                probeDetail = .error(error)
            }
        } else {
            alive = false
            probeDetail = .unavailable
        }
        let elapsed = start.duration(to: self.clock.monotonicNow())
        guard stillCurrent() else { return nil }
        // An overlapping check verified this same connection while we waited.
        // Reuse its answer for supervision without reporting a new success.
        if automatic, self.lastSuccessfulProbe != successAtStart,
           case .error(let error) = probeDetail, (error as? URLError)?.code == .timedOut {
            return (true, elapsed)
        }
        if self.lastSuccessfulProbe > probeSequence { return (alive, elapsed) }
        if alive {
            self.lastSuccessfulProbe = probeSequence
            self.uploadProbeDeadline = nil
            self.noteJournalHeard()
            self.connectionHeardSink?(ConnectionHeardEvent(pairingIdentity: self.dialedPairingIdentity))
        }
        if let listenerGeneration,
           let fingerprint,
           self.latestStartedProbeSequenceByEpoch[attemptEpoch] == probeSequence,
           self.connectionEpoch == active.epoch {
            self.latestListenerObservation = HomeListenerObservation(
                journalFingerprint: fingerprint,
                connectionEpoch: active.epoch,
                probeSequence: probeSequence,
                generation: listenerGeneration,
                observedAt: self.clock.monotonicNow()
            )
        }
        // A healthy line answers every few seconds; log a change, and every failure.
        let unchangedHealthy = alive && self.lastProbeAlive == true
        self.lastProbeAlive = alive
        if !unchangedHealthy, let diagnosticLog = self.diagnosticLog {
            diagnosticLog.append(
                category: .tunnel,
                message: alive ? AppStrings.ios_tunnel_probeconnection2_native() : AppStrings.ios_tunnel_probenotreachable(),
                detail: AppStrings.ios_tunnel_probeconnection(
                    "\(elapsed)",
                    "\(probeDetail.render())",
                    "\(self.connectionIdentityDetail(port: localPort, epoch: active.epoch))"
                )
            )
        }
        return (alive, elapsed)
    }

    private func connectionIdentityDetail(port: Int?, epoch: UInt64?) -> String {
        AppStrings.ios_tunnel_connectionidentitydetail_native(AppStrings.ios_presentation_tunnelmanager_n66("\(port.map(String.init) ?? "none")"), AppStrings.ios_presentation_tunnelmanager_n67("\(epoch.map(String.init) ?? "none")"))
    }

    func diagnosticSnapshotLines() -> [String] {
        let now = self.clock.monotonicNow()
        var lines = [AppStrings.ios_tunnel_lines_native(AppStrings.ios_presentation_tunnelmanager_n68("\(self.journalFingerprint ?? "unavailable")"))]
        lines.append(AppStrings.ios_tunnel_diagnosticsnapshotlines8("\(self.effectiveScenePhase.rawValue)"))
        if let episode = self.brokerWaitEpisode {
            let age = max(episode.startedAt.duration(to: now).components.seconds, 0)
            let next: String
            if let deadline = episode.nextCadenceDeadline {
                next = AppStrings.ios_presentation_tunnelmanager_n70("\(max(now.duration(to: deadline).components.seconds, 0))")
            } else {
                next = AppStrings.ios_presentation_tunnelmanager_n71()
            }
            lines.append(AppStrings.ios_tunnel_next("\(age)", "\(episode.reraceCount)", "\(next)"))
        } else {
            lines.append(AppStrings.ios_tunnel_diagnosticsnapshotlines())
        }
        if let observation = self.latestListenerObservation,
           observation.journalFingerprint == self.journalFingerprint,
           observation.connectionEpoch == self.connectionEpoch {
            let age = max(observation.observedAt.duration(to: now).components.seconds, 0)
            lines.append(AppStrings.ios_tunnel_diagnosticsnapshotlines6("\(observation.generation)", "\(age)"))
        } else {
            lines.append(AppStrings.ios_tunnel_diagnosticsnapshotlines5())
        }
        lines.append(AppStrings.ios_tunnel_candidatetelemetry("\(self.telemetryCompleteness.rawValue)"))
        let candidates = self.candidateTelemetry.values.sorted { $0.ordinal < $1.ordinal }
        for candidate in candidates.prefix(maximumSnapshotCandidateLines) {
            lines.append(self.candidateLine(for: candidate.ordinal))
        }
        let omitted = self.candidateTelemetryTotal - candidates.count
        if omitted > 0 {
            lines.append(AppStrings.ios_tunnel_diagnosticsnapshotlines2("\(omitted)"))
        }
        let paired = self.pairedJournalAddresses()
        lines.append(AppStrings.ios_tunnel_diagnosticsnapshotlines4())
        for endpoint in paired.endpoints {
            let scope = endpoint.scope.isEmpty ? "" : " (\(endpoint.scope))"
            lines.append("  \(JournalAddress.display(host: endpoint.host, port: endpoint.port))\(scope)")
        }
        lines.append(AppStrings.ios_tunnel_diagnosticsnapshotlines7_native(AppStrings.ios_presentation_tunnelmanager_n82("\(paired.relayHost ?? "off")")))
        if self.state.isConnected, let connectedAddress = self.connectedAddress {
            lines.append(AppStrings.ios_tunnel_diagnosticsnapshotlines3("\(connectedAddress)"))
        }
        lines.append(contentsOf: self.connectionHistoryLines())
        return lines
    }

    private func connectionHistoryLines() -> [String] {
        let formatter = DiagnosticTimestamp.makeFormatter()
        let outcomes = AttemptOutcome.Kind.allCases.map { "\($0.rawValue) \(self.attemptOutcomeCounts[$0] ?? 0)" }
        var lines = [AppStrings.ios_tunnel_attempt_sincelaunch(outcomes.joined(separator: ", "))]
        if let lastAttempt {
            lines.append(AppStrings.ios_tunnel_attempt_lastheader())
            lines.append(contentsOf: lastAttempt.detailLines(formatter: formatter).map { "  \($0)" })
        }
        if let lastFailedAttempt {
            lines.append(AppStrings.ios_tunnel_attempt_lastfailedheader())
            lines.append(contentsOf: lastFailedAttempt.detailLines(formatter: formatter).map { "  \($0)" })
        }
        let rows = self.recentConnections.rows
        if !rows.isEmpty {
            lines.append(AppStrings.ios_tunnel_recent_header())
            lines.append(contentsOf: rows.reversed().map {
                "  \($0.reportLine(formatter: formatter, heardAt: self.lastHeardAt))"
            })
        }
        return lines
    }

    /// Saves the journal's current direct addresses on the pairing, so later dials use them after a
    /// restart or days offline. The address this connection came through is kept even when the
    /// list leaves it out; an empty result changes nothing.
    private func adoptJournalAddresses(_ fetched: [LocalEndpoint], keeping connected: LocalEndpoint?) async {
        var addresses = fetched
        if let connected,
           !addresses.contains(where: { $0.host == connected.host && $0.port == connected.port }) {
            addresses.append(connected)
        }
        let snap = self.store.snapshot()
        guard !addresses.isEmpty, let pairing = snap.pairing, addresses != pairing.localEndpoints else { return }
        guard (try? await self.store.replaceLocalEndpoints(addresses, pairingGen: snap.pairingGeneration)) == true,
              let updated = self.store.snapshot().pairing else { return }
        await self.endpointCache.bootstrap(from: updated)
        self.diagnosticLog?.append(
            category: .tunnel,
            message: AppStrings.ios_tunnel_adoptjournaladdresses(),
            detail: addresses.map { JournalAddress.display(host: $0.host, port: $0.port) }.joined(separator: ", ")
        )
    }

    /// The paired journal's direct endpoints, and the relay host only when the next dial
    /// would include the relay (the same rule `candidateList` applies). No instance ID, no token.
    func pairedJournalAddresses() -> (endpoints: [LocalEndpoint], relayHost: String?) {
        let snap = self.store.snapshot()
        guard let pairing = snap.pairing else { return ([], nil) }
        #if SOLSTONE_SPL2
        if pairing.keyed?.isRelay == true {
            return (pairing.localEndpoints, URL(string: pairing.relayEndpoint)?.host)
        }
        #endif
        var relayHost: String?
        if !snap.isLiveRelayDisabled {
            for case .relay(let endpoint, _, _) in TransportEndpoint.candidates(for: pairing) {
                relayHost = endpoint.host
            }
        }
        return (pairing.localEndpoints, relayHost)
    }

    func reconnectCountLastFiveMinutes(now: Date = Date()) -> Int {
        self.pruneReconnects(now: now)
        return self.reconnectOccurredAt.count
    }

    private func noteReconnectOccurred(now: Date = Date()) {
        self.pruneReconnects(now: now)
        self.reconnectOccurredAt.append(now)
    }

    private func pruneReconnects(now: Date) {
        let cutoff = now.addingTimeInterval(-300)
        self.reconnectOccurredAt.removeAll { $0 < cutoff }
    }

    private static func milliseconds(for duration: Duration) -> Int {
        let components = duration.components
        let fromSeconds = components.seconds * 1_000
        let fromAttoseconds = components.attoseconds / 1_000_000_000_000_000
        return Int(fromSeconds + fromAttoseconds)
    }

    /// Arms the retry timer. Each failed attempt advances the backoff once; re-arming a
    /// timer that is already pending (`advancingBackoff: false`) keeps the delay it earned.
    private func scheduleReconnect(for error: TunnelError, epoch: UInt64? = nil, advancingBackoff: Bool = true) {
        if let epoch, !self.isCurrentAttempt(epoch) { return }
        guard error.isRetryable else {
            self.cancelReconnect()
            return
        }
        guard self.isNetworkSatisfied != false else { return }
        guard self.effectiveScenePhase != .background || self.isBackgroundAutoReconnectAllowed() else {
            self.cancelReconnect()
            return
        }
        let scheduledEpoch = epoch ?? self.activeAttemptEpoch
        if advancingBackoff, self.retryTask != nil,
           let retry = self.armedRetry, retry.standsBehindDial, retry.epoch == scheduledEpoch {
            return
        }
        let delay: Duration
        if !advancingBackoff, let earned = self.lastScheduledReconnectDelay {
            delay = earned
        } else {
            delay = self.reconnectBackoff.nextDelay().delay
            self.lastScheduledReconnectDelay = delay
        }
        self.cancelReconnect()
        self.armedRetry = ArmedRetry(epoch: scheduledEpoch, dueAt: self.clock.monotonicNow() + delay)
        let displaySeconds = Self.displaySeconds(for: delay)
        let components = delay.components
        let wholeSeconds = max(Int(components.seconds), 0)
        let fractional = delay - .seconds(components.seconds)
        log.info("[solstone-swift] scheduling reconnect in \(String(describing: delay), privacy: .public) for \(String(describing: error), privacy: .public)")
        self.diagnosticLog?.append(
            category: .tunnel,
            message: AppStrings.ios_tunnel_schedulereconnect2(),
            detail: AppStrings.ios_tunnel_schedulereconnect("\(Self.milliseconds(for: delay))", "\(error.diagnosticLabel)")
        )
        self.reconnectCountdown = displaySeconds
        let clock = self.clock
        self.retryTask = Task { [weak self] in
            if fractional > .zero {
                await clock.sleep(for: fractional)
                if Task.isCancelled { return }
            }
            for remaining in stride(from: wholeSeconds, through: 1, by: -1) {
                guard let self, !Task.isCancelled else { return }
                if !self.isArmedRetryCurrent {
                    self.retryTask = nil
                    return
                }
                self.reconnectCountdown = remaining
                await clock.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            guard let self, !Task.isCancelled else { return }
            if let closing = self.connectTask, closing.isCancelled {
                // why: connect() skips while a dial the watchdog ended is still closing, and a
                // skipped retry is lost.
                await closing.value
                if Task.isCancelled { return }
            }
            // why: the timer has fired, so nothing is pending; the path handler reads this.
            self.retryTask = nil
            if !self.isArmedRetryCurrent { return }
            self.reconnectCountdown = nil
            guard self.effectiveScenePhase != .background || self.isBackgroundAutoReconnectAllowed() else { return }
            // why: the network can go while the retry sleeps. Its return arms the next one.
            if self.isNetworkSatisfied == false { return }
            await self.connect()
        }
    }

    /// False once another attempt has replaced the one the armed retry follows.
    private var isArmedRetryCurrent: Bool {
        guard let epoch = self.armedRetry?.epoch else { return true }
        return self.isCurrentAttempt(epoch)
    }

    private static func displaySeconds(for duration: Duration) -> Int {
        let components = duration.components
        let seconds = Int(components.seconds) + (components.attoseconds > 0 ? 1 : 0)
        return max(seconds, 1)
    }

    private func applyPathStatus(_ status: NetworkPathStatus) {
        self.currentPathStatus = status
        self.isNetworkSatisfied = status.isSatisfied
        self.currentInterfaceIsWiFi = status.isWiFi
    }

    private func pathStatusDetail(_ status: NetworkPathStatus) -> String {
        let interface = self.pathInterfaceBucket(status).rawValue
        let satisfied = status.isSatisfied ? AppStrings.ios_tunnel_pathstatusdetail2_native() : "unsatisfied"
        return AppStrings.ios_tunnel_pathstatusdetail("\(interface)", "\(satisfied)", "\(status.isExpensive)", "\(status.isConstrained)")
    }

    private func pathMeaningfulSignature(_ status: NetworkPathStatus) -> PathMeaningfulSignature {
        PathMeaningfulSignature(
            interface: self.pathInterfaceBucket(status),
            isSatisfied: status.isSatisfied
        )
    }

    private func pathInterfaceBucket(_ status: NetworkPathStatus) -> PathInterfaceBucket {
        if status.isWiFi {
            return .wifi
        }
        if status.isCellular {
            return .cellular
        }
        return .other
    }

    private func candidateList(
        pairingOverride: StoredPairing? = nil,
        permit: PairingMutationPermit
    ) async throws -> ([TransportEndpoint], PairingCredentialSnapshot) {
        let initialSnap = self.store.snapshot()
        let pairing: StoredPairing
        if let pairingOverride {
            pairing = pairingOverride
        } else {
            guard let loaded = initialSnap.pairing else {
                throw TunnelError.revoked
            }
            pairing = loaded
        }

#if SOLSTONE_SPL2
        if let keyed = pairing.keyed {
            guard permit.isValid else { throw CancellationError() }
            if keyed.isRelay {
                guard !initialSnap.isLiveRelayDisabled,
                      let relayURL = URL(string: pairing.relayEndpoint),
                      let scheme = relayURL.scheme?.lowercased(),
                      scheme == "https" || scheme == "wss",
                      relayURL.host != nil else {
                    throw TunnelError.unreachable
                }
                return ([.relay(endpoint: relayURL, instanceID: pairing.instanceID, deviceToken: "")], initialSnap)
            }
            let direct = pairing.localEndpoints.map {
                TransportEndpoint.lan(host: $0.host, port: $0.port, scope: $0.scope)
            }
            guard !direct.isEmpty else { throw TunnelError.unreachable }
            return (direct, initialSnap)
        }
#endif

        if pairingOverride == nil {
            let capturedPairingGen = initialSnap.pairingGeneration
            let capturedMutationGen = initialSnap.accessMutationGeneration
            let refresh = await self.deviceTokenRefresher.refreshIfNeeded(pairing: pairing, now: Date())
            guard permit.isValid, self.store.snapshot().pairingGeneration == capturedPairingGen else { throw CancellationError() }
            switch refresh {
            case .refreshed(let updated):
                let persisted = (try? await self.store.persistRefreshedPairing(updated, pairingGen: capturedPairingGen, mutationGen: capturedMutationGen, mayPublish: { permit.isValid })) ?? false
                if !persisted {
                    let postSnap = self.store.snapshot()
                    guard postSnap.pairing != nil else {
                        throw TunnelError.revoked
                    }
                }
            case .notNeeded, .transientFailure:
                break
            case .definitiveAuthFailure:
                let postSnap = self.store.snapshot()
                guard postSnap.pairing != nil else {
                    throw TunnelError.revoked
                }
            }
        }

        guard permit.isValid else { throw CancellationError() }
        let cachedCandidates = await self.endpointCache.endpoints()
        let post = self.store.snapshot()
        guard permit.isValid, post.pairingGeneration == initialSnap.pairingGeneration else { throw CancellationError() }
        guard let postPairing = post.pairing else { throw TunnelError.revoked }

        let bootstrapPairing: StoredPairing
#if DEBUG && targetEnvironment(simulator)
        if let integrationGateRelayOnlyCandidatePolicy {
            bootstrapPairing = integrationGateRelayOnlyCandidatePolicy.bootstrapPairing(from: postPairing)
        } else {
            bootstrapPairing = postPairing
        }
#else
        bootstrapPairing = postPairing
#endif
        let bootstrapCandidates = TransportEndpoint.candidates(for: bootstrapPairing)

#if DEBUG && targetEnvironment(simulator)
        let effectiveCachedCandidates: [TransportEndpoint]
        if let integrationGateRelayOnlyCandidatePolicy {
            effectiveCachedCandidates = integrationGateRelayOnlyCandidatePolicy.filterCachedCandidates(cachedCandidates)
        } else {
            effectiveCachedCandidates = cachedCandidates
        }
#else
        let effectiveCachedCandidates = cachedCandidates
#endif
        var seenDirects = Set<String>()
        var directCandidates: [TransportEndpoint] = []
        for endpoint in effectiveCachedCandidates + bootstrapCandidates {
            guard let key = self.directCandidateKey(for: endpoint),
                  seenDirects.insert(key).inserted
            else {
                continue
            }
            directCandidates.append(endpoint)
        }
        let relayCandidates: [TransportEndpoint]
        if post.isLiveRelayDisabled {
            relayCandidates = []
        } else {
            relayCandidates = bootstrapCandidates.filter { endpoint in
                if case .relay = endpoint {
                    return true
                }
                return false
            }
        }

        let candidates = directCandidates + relayCandidates
#if DEBUG && targetEnvironment(simulator)
        if integrationGateRelayOnlyCandidatePolicy != nil {
            self.integrationGateCandidateBuildSummary = IntegrationGateCandidateBuildSummary(
                originalLocalEndpointCount: postPairing.localEndpoints.count,
                cachedDirectCandidateCount: cachedCandidates.filter { self.directCandidateKey(for: $0) != nil }.count,
                bootstrapDirectCandidateCount: bootstrapCandidates.filter { self.directCandidateKey(for: $0) != nil }.count,
                returnedDirectCandidateCount: candidates.filter { self.directCandidateKey(for: $0) != nil }.count,
                returnedRelayCandidateCount: relayCandidates.count
            )
        }
#endif
        if candidates.isEmpty {
            throw TunnelError.unreachable
        }
        return (candidates, post)
    }

    /// How many routes the transport dials for these candidates. A private address is listed twice,
    /// pinned to an interface and not, but each host and port is dialed once, and at most one relay.
    nonisolated static func dialedCount(for candidates: [TransportEndpoint]) -> Int {
        var directs = Set<String>()
        var hasRelay = false
        for candidate in candidates {
            switch candidate {
            case .lan(let host, let port, _, _):
                guard let port = UInt16(exactly: port) else { continue }
                directs.insert("\(host):\(port)")
            case .relay:
                hasRelay = true
            }
        }
        return directs.count + (hasRelay ? 1 : 0)
    }

    private func directCandidateKey(for endpoint: TransportEndpoint) -> String? {
        guard case .lan(let host, let port, let scope, let unpinnedInterface) = endpoint else {
            return nil
        }
        return "\(host)|\(port)|\(scope)|unpinned=\(unpinnedInterface)"
    }

    private func handleStageChange(_ event: TransportStage, epoch: UInt64, dialGeneration: UInt64) {
#if DEBUG && targetEnvironment(simulator)
        self.integrationGateLastTransportStage = event
#endif
        switch event {
        case .preparingCandidates:
            break
        case .racing:
            self.appendStage(.raceCandidates)
        case .awaitingBroker:
            self.redriveBaselineSignature = self.currentPathStatus.map(self.pathMeaningfulSignature)
            self.state = .waitingForHome
            self.cancelConnectWatchdog()
            self.startBrokerWaitEpisodeIfNeeded()
            self.waitingRedriveTask = nil
            self.waitingRedriveID = nil
            self.diagnosticLog?.append(category: .tunnel, message: AppStrings.ios_presentation_tunnelmanager_n94())
        case .tlsHandshaking:
            if self.telemetryCompleteness == .complete || self.telemetryCompleteness == .unavailable {
                self.completeStage(.raceCandidates)
            }
            self.appendStage(.tlsHandshake)
        case .muxReady:
            self.completeStage(.tlsHandshake)
            self.appendStage(.muxReady)
            self.completeStage(.muxReady)
        case .loopbackReady(let port):
            self.appendStage(.loopback, detail: AppStrings.ios_tunnel_handlestagechange2("\(port)"))
        case .failed(let message):
            _ = message
            self.diagnosticLog?.append(category: .tunnel, severity: .warning, message: AppStrings.ios_presentation_tunnelmanager_n96())
        case .attemptEvent(let event):
            guard dialGeneration == self.currentDialGeneration else { return }
            self.handleAttemptEvent(event, epoch: epoch)
        case .attemptUpdatesFinished:
            guard dialGeneration == self.currentDialGeneration else { return }
            self.handleAttemptUpdatesFinished(epoch: epoch)
        case .attemptUpdatesUnavailable:
            guard dialGeneration == self.currentDialGeneration else { return }
            self.telemetryCompleteness = .unavailable
            self.completeStage(.raceCandidates)
        case .unknownJournal:
            // Taken before the attempt check, at the dial's stage callback.
            break
        }
    }

    private func endpoint(for mode: ConnectionMode?) -> ConnectionEndpoint {
        switch mode {
        case .plDirect:
            return .lan
        case .plViaSpl, nil:
            return .remote
        }
    }

    func mapTransportError(_ error: Error) -> TunnelError {
        if let tunnelError = error as? TunnelError {
            return tunnelError
        }
        if let cfError = error as? CFTunnelTransportError, cfError == .missingPairing {
            return .revoked
        }
        if let sessionError = error as? SessionError {
            switch sessionError {
            case .unreachable, .transportFailed, .inboundClosed, .notEntitled:
                return .unreachable
            case .authRefreshRequired:
                // why: a relay or WAF auth challenge is always retryable. Neither can end the pairing.
                return .unreachable
            case .revoked:
                return .revoked
            case .refusalsExhausted:
                // why: the credential has stopped; the pairing stays until a new pairing replaces it.
                return .refusalsExhausted
            case .refused, .certificateUnknown:
                // why: the journal answered and refused for now; keep retrying, never the revoked copy.
                return .unreachable
            case .tlsFailed, .unknownJournal:
                return .tlsHandshakeFailed
            case .directKeepaliveMissed, .relayKeepaliveMissed, .notConnected:
                return .muxTeardown
            }
        }
        return .unknown(String(describing: error))
    }

    private func attemptFailure(for error: any Error) -> AttemptFailure {
        .error(
            tunnel: self.mapTransportError(error).caseName,
            session: (error as? SessionError)?.caseName
        )
    }

    private func shouldScheduleReconnect(after error: Error) -> Bool {
        guard let sessionError = error as? SessionError, sessionError == .notEntitled else {
            self.consecutiveNotEntitled = 0
            return true
        }

        self.consecutiveNotEntitled += 1
        guard self.consecutiveNotEntitled < notEntitledAutoReconnectLimit else {
            log.info("[solstone-swift] relay not entitled repeated; stopping automatic reconnect")
            self.diagnosticLog?.append(
                category: .tunnel,
                severity: .warning,
                message: AppStrings.ios_tunnel_shouldschedulereconnect2(),
                detail: AppStrings.ios_tunnel_shouldschedulereconnect("\(self.consecutiveNotEntitled)", "\(notEntitledAutoReconnectLimit)")
            )
            return false
        }
        return true
    }
}
