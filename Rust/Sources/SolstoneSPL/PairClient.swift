// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Network
import os
import SolstoneRust
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

private let pairLog = SPLLogging.logger(for: .pair)

public enum PairError: Error, Equatable, Sendable {
    case csrBuildFailed
    case lanRequestFailed(underlying: (any Error & Sendable)?)
    case lanCAFingerprintMismatch
    case lanResponseInvalid(status: Int?)
    case lanClosedBeforeResponse
    case nonceExpired
    case pairingWindowClosed
    case lanCandidatesExhausted(sawCAFingerprintMismatch: Bool)
    case relayRequestFailed(underlying: (any Error & Sendable)?)
    case relayResponseInvalid(status: Int?)
    case relayInstanceMismatch
    case relayAccessInvalid
    case attestationRejected(status: Int)
    case directAddressNotLocal
    case directInstanceMismatch
    case localNetworkDenied

    var statusCode: Int? {
        switch self {
        case .lanResponseInvalid(let status),
             .relayResponseInvalid(let status):
            return status
        case .attestationRejected(let status):
            return status
        default:
            return nil
        }
    }

    public static func == (lhs: PairError, rhs: PairError) -> Bool {
        switch (lhs, rhs) {
        case (.csrBuildFailed, .csrBuildFailed),
             (.lanRequestFailed, .lanRequestFailed),
             (.lanCAFingerprintMismatch, .lanCAFingerprintMismatch),
             (.lanClosedBeforeResponse, .lanClosedBeforeResponse),
             (.nonceExpired, .nonceExpired),
             (.pairingWindowClosed, .pairingWindowClosed),
             (.relayRequestFailed, .relayRequestFailed),
             (.relayInstanceMismatch, .relayInstanceMismatch),
             (.relayAccessInvalid, .relayAccessInvalid),
             (.directAddressNotLocal, .directAddressNotLocal),
             (.directInstanceMismatch, .directInstanceMismatch),
             (.localNetworkDenied, .localNetworkDenied):
            return true
        case (.lanCandidatesExhausted(let lhsSawCA), .lanCandidatesExhausted(let rhsSawCA)):
            return lhsSawCA == rhsSawCA
        case (.lanResponseInvalid(let lhsStatus), .lanResponseInvalid(let rhsStatus)):
            return lhsStatus == rhsStatus
        case (.relayResponseInvalid(let lhsStatus), .relayResponseInvalid(let rhsStatus)):
            return lhsStatus == rhsStatus
        case (.attestationRejected(let lhsStatus), .attestationRejected(let rhsStatus)):
            return lhsStatus == rhsStatus
        default:
            return false
        }
    }
}

// MARK: - Rust FFI DTOs for `spl_pair_start` / `spl_pair_cancel`

struct PairStartDirectCandidateRequest: Encodable, Sendable {
    let host: String
    let port: UInt16
}

struct PairStartDirectParamsRequest: Encodable, Sendable {
    let candidates: [PairStartDirectCandidateRequest]
    let nonceHex: String
    let caFPPrefixHex: String

    private enum CodingKeys: String, CodingKey {
        case candidates
        case nonceHex = "nonce_hex"
        case caFPPrefixHex = "ca_fp_prefix_hex"
    }
}

struct PairStartRelayParamsRequest: Encodable, Sendable {
    let sHex: String
    let caFPSPKIHex: String
    let relayOrigin: String

    private enum CodingKeys: String, CodingKey {
        case sHex = "s_hex"
        case caFPSPKIHex = "ca_fp_spki_hex"
        case relayOrigin = "relay_origin"
    }
}

struct PairStartRequest: Encodable, Sendable {
    let opID: UInt64
    let direct: PairStartDirectParamsRequest?
    let relay: PairStartRelayParamsRequest?
    let deviceLabel: String
    let additionalFields: [String: String]
    let staggerMS: UInt64?
    let strictHTTPS: Bool
    let skipEnroll: Bool

    private enum CodingKeys: String, CodingKey {
        case opID = "op_id"
        case direct
        case relay
        case deviceLabel = "device_label"
        case additionalFields = "additional_fields"
        case staggerMS = "stagger_ms"
        case strictHTTPS = "strict_https"
        case skipEnroll = "skip_enroll"
    }
}

struct PairStartResponse: Decodable, Sendable {
    let opID: UInt64
    let kind: String
    let credential: RustCredential
    let winningEndpoint: RustEndpointAddr?
    let pairStatus: Int
    let relayAccessRejected: String?
    let enrollStatus: Int?
    let enrollError: PairEnrollErrorSummary?

    struct PairEnrollErrorSummary: Decodable, Sendable {
        let code: String
    }

    private enum CodingKeys: String, CodingKey {
        case opID = "op_id"
        case kind, credential
        case winningEndpoint = "winning_endpoint"
        case pairStatus = "pair_status"
        case relayAccessRejected = "relay_access_rejected"
        case enrollStatus = "enroll_status"
        case enrollError = "enroll_error"
    }
}

private struct PairCancelResponse: Decodable {
    let cancelled: Bool
}

private enum PairOpIDGenerator {
    // High bit set so explicit client op_ids never collide with Rust's auto counter.
    private static let state = OSAllocatedUnfairLock(initialState: UInt64(1) << 62)

    static func next() -> UInt64 {
        state.withLock { current in
            current &+= 1
            if current == 0 { current = (UInt64(1) << 62) + 1 }
            return current
        }
    }
}

private final class PairCancelBox: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var finished = false
    }

    let opID: UInt64
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let cancelFn: @Sendable (UInt64) -> Bool

    init(opID: UInt64, cancelFn: @escaping @Sendable (UInt64) -> Bool) {
        self.opID = opID
        self.cancelFn = cancelFn
    }

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    func markFinished() {
        state.withLock { $0.finished = true }
    }

    func cancel() {
        let shouldFire = state.withLock { s -> Bool in
            s.cancelled = true
            return !s.finished
        }
        guard shouldFire else { return }
        if !cancelFn(opID) {
            // Handle the tiny race where `onCancel` ran before `spl_pair_start`
            // registered `opID` on the worker queue.
            let delays: [DispatchTimeInterval] = [.milliseconds(20), .milliseconds(100)]
            for delay in delays {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    let stillRunning = self.state.withLock { !$0.finished }
                    if stillRunning {
                        _ = self.cancelFn(self.opID)
                    }
                }
            }
        }
    }
}

enum LocalNetworkProbeOutcome: Equatable, Sendable {
    case denied
    case grantedAfterWait
    case notDenied
    case cancelled
}

enum LocalNetworkProbeTimerKind: Equatable, Sendable {
    case initialProbe
    case deactivationGrace
    case promptCeiling
    case postActiveSettle
    case inactiveCeiling
}

struct LocalNetworkProbeTimeouts: Equatable, Sendable {
    let initialProbe: Duration
    let deactivationGrace: Duration
    let promptCeiling: Duration
    let postActiveSettle: Duration
    let inactiveCeiling: Duration

    init(
        initialProbe: Duration = .milliseconds(450),
        deactivationGrace: Duration = .milliseconds(450),
        promptCeiling: Duration = .seconds(30),
        postActiveSettle: Duration = .milliseconds(450),
        inactiveCeiling: Duration = .seconds(300)
    ) {
        self.initialProbe = initialProbe
        self.deactivationGrace = deactivationGrace
        self.promptCeiling = promptCeiling
        self.postActiveSettle = postActiveSettle
        self.inactiveCeiling = inactiveCeiling
    }

    func duration(for kind: LocalNetworkProbeTimerKind) -> Duration {
        switch kind {
        case .initialProbe: initialProbe
        case .deactivationGrace: deactivationGrace
        case .promptCeiling: promptCeiling
        case .postActiveSettle: postActiveSettle
        case .inactiveCeiling: inactiveCeiling
        }
    }
}

enum LocalNetworkProbeEvent: Equatable, Sendable {
    case localNetworkDenied
    case pathSatisfied
    case terminalFailure
    case willResignActive
    case didBecomeActive
    case timerFired(UInt64)
}

struct LocalNetworkProbeMachine: Sendable {
    struct ArmedTimer: Equatable, Sendable {
        let generation: UInt64
        let kind: LocalNetworkProbeTimerKind
    }

    struct Settlement: Equatable, Sendable {
        let outcome: LocalNetworkProbeOutcome
        let markPrompted: Bool
    }

    struct Step: Equatable, Sendable {
        var cancelTimer = false
        var armTimer: ArmedTimer?
        var settle: Settlement?
    }

    let hasPrompted: Bool
    private(set) var lifecycleAttached = false
    private(set) var started = false
    private(set) var settled = false
    private(set) var sawDenied = false
    private(set) var appIsInactive = false
    private(set) var sawWillResignActive = false
    private(set) var sawPromptDismissalPulse = false
    private(set) var activeTimer: ArmedTimer?
    private var nextGeneration: UInt64 = 1
    private var pendingEvents: [LocalNetworkProbeEvent] = []

    init(hasPrompted: Bool) {
        self.hasPrompted = hasPrompted
    }

    mutating func attachLifecycle(initiallyInactive: Bool) -> Step {
        guard !settled, !lifecycleAttached else { return Step() }
        lifecycleAttached = true
        appIsInactive = initiallyInactive
        guard !pendingEvents.isEmpty else { return Step() }
        let queued = pendingEvents
        pendingEvents.removeAll()
        var combined = Step()
        for event in queued {
            let next = applyAttached(event)
            if next.cancelTimer { combined.cancelTimer = true }
            if let armed = next.armTimer { combined.armTimer = armed }
            if let settlement = next.settle {
                combined.armTimer = nil
                combined.settle = settlement
                return combined
            }
        }
        return combined
    }

    mutating func start() -> Step {
        guard !settled, !started else { return Step() }
        started = true
        return arm(.initialProbe)
    }

    mutating func apply(_ event: LocalNetworkProbeEvent) -> Step {
        guard !settled else { return Step() }
        guard lifecycleAttached else {
            pendingEvents.append(event)
            return Step()
        }
        return applyAttached(event)
    }

    mutating func cancel() -> Step {
        guard !settled else { return Step() }
        return finish(.cancelled, markPrompted: false)
    }

    private mutating func applyAttached(_ event: LocalNetworkProbeEvent) -> Step {
        if !started {
            switch event {
            case .willResignActive:
                appIsInactive = true
                sawWillResignActive = true
                return Step()
            case .didBecomeActive:
                if appIsInactive && sawWillResignActive {
                    sawPromptDismissalPulse = true
                }
                appIsInactive = false
                return Step()
            case .localNetworkDenied, .pathSatisfied, .terminalFailure, .timerFired:
                return Step()
            }
        }

        if !sawDenied {
            switch event {
            case .pathSatisfied, .terminalFailure:
                // Never mark prompted on pre-denial satisfaction (off-subnet private IPs
                // and CGNAT can report `.satisfied` without ever presenting the prompt).
                return finish(.notDenied, markPrompted: false)
            case .willResignActive:
                appIsInactive = true
                sawWillResignActive = true
                // Keep `.initialProbe` running so non-denied failures while backgrounding do not hang.
                return Step()
            case .didBecomeActive:
                if appIsInactive && sawWillResignActive {
                    sawPromptDismissalPulse = true
                }
                appIsInactive = false
                return Step()
            case .timerFired(let generation):
                guard activeTimer?.generation == generation else { return Step() }
                activeTimer = nil
                return finish(.notDenied, markPrompted: false)
            case .localNetworkDenied:
                sawDenied = true
                return armForDeniedState()
            }
        }

        switch event {
        case .localNetworkDenied:
            return Step()
        case .pathSatisfied:
            return finish(.grantedAfterWait, markPrompted: true)
        case .willResignActive:
            appIsInactive = true
            sawWillResignActive = true
            if activeTimer?.kind == .inactiveCeiling {
                return Step()
            }
            return arm(.inactiveCeiling)
        case .didBecomeActive:
            guard appIsInactive else { return Step() }
            appIsInactive = false
            if sawWillResignActive {
                return arm(.postActiveSettle)
            }
            // Cold-launch `.inactive -> .active` completion with no prior `willResignActive`.
            return armForDeniedState()
        case .timerFired(let generation):
            guard let active = activeTimer, active.generation == generation else { return Step() }
            activeTimer = nil
            return finish(.denied, markPrompted: active.kind != .inactiveCeiling)
        case .terminalFailure:
            return finish(.denied, markPrompted: false)
        }
    }

    private mutating func armForDeniedState() -> Step {
        if appIsInactive {
            return arm(.inactiveCeiling)
        }
        if sawPromptDismissalPulse {
            return arm(.postActiveSettle)
        }
        if !hasPrompted {
            return arm(.promptCeiling)
        }
        return arm(.deactivationGrace)
    }

    private mutating func arm(_ kind: LocalNetworkProbeTimerKind) -> Step {
        let hadTimer = activeTimer != nil
        let generation = nextGeneration
        nextGeneration &+= 1
        if nextGeneration == 0 { nextGeneration = 1 }
        let armed = ArmedTimer(generation: generation, kind: kind)
        activeTimer = armed
        return Step(cancelTimer: hadTimer, armTimer: armed, settle: nil)
    }

    private mutating func finish(
        _ outcome: LocalNetworkProbeOutcome,
        markPrompted: Bool
    ) -> Step {
        settled = true
        let hadTimer = activeTimer != nil
        activeTimer = nil
        pendingEvents.removeAll()
        return Step(
            cancelTimer: hadTimer,
            armTimer: nil,
            settle: Settlement(outcome: outcome, markPrompted: markPrompted)
        )
    }
}

final class LocalNetworkProbeController: @unchecked Sendable {
    typealias CancelFn = @Sendable () -> Void
    typealias ScheduleAfter = @Sendable (Duration, @escaping @Sendable () -> Void) -> CancelFn
    typealias MarkPrompted = @Sendable () -> Void

    private struct State {
        var machine: LocalNetworkProbeMachine
        var continuation: CheckedContinuation<LocalNetworkProbeOutcome, Never>?
        var cancelActiveTimer: CancelFn?
        var cleanups: [CancelFn] = []
    }

    private struct Effects {
        var cancelTimer: CancelFn?
        var armTimer: LocalNetworkProbeMachine.ArmedTimer?
        var cleanups: [CancelFn] = []
        var settlement: LocalNetworkProbeMachine.Settlement?
        var continuation: CheckedContinuation<LocalNetworkProbeOutcome, Never>?
    }

    private let timeouts: LocalNetworkProbeTimeouts
    private let scheduleAfter: ScheduleAfter
    private let markPrompted: MarkPrompted
    private let state: OSAllocatedUnfairLock<State>

    init(
        hasPrompted: Bool,
        timeouts: LocalNetworkProbeTimeouts = LocalNetworkProbeTimeouts(),
        scheduleAfter: @escaping ScheduleAfter,
        markPrompted: @escaping MarkPrompted
    ) {
        self.timeouts = timeouts
        self.scheduleAfter = scheduleAfter
        self.markPrompted = markPrompted
        self.state = OSAllocatedUnfairLock(
            initialState: State(machine: LocalNetworkProbeMachine(hasPrompted: hasPrompted))
        )
    }

    func attachLifecycle(initiallyInactive: Bool, cleanup: @escaping CancelFn) {
        let (effects, runCleanupNow) = state.withLock { s -> (Effects, Bool) in
            if s.machine.settled {
                return (Effects(), true)
            }
            s.cleanups.append(cleanup)
            let step = s.machine.attachLifecycle(initiallyInactive: initiallyInactive)
            return (extractEffects(from: step, state: &s), false)
        }
        if runCleanupNow {
            cleanup()
            return
        }
        execute(effects)
    }

    @discardableResult
    func registerCleanup(_ cleanup: @escaping CancelFn) -> Bool {
        let runNow = state.withLock { s -> Bool in
            if s.machine.settled {
                return true
            }
            s.cleanups.append(cleanup)
            return false
        }
        if runNow {
            cleanup()
            return false
        }
        return true
    }

    func start(
        continuation: CheckedContinuation<LocalNetworkProbeOutcome, Never>,
        startTransport: () -> Void
    ) {
        let (shouldStartTransport, effects, preSettledOutcome) = state.withLock {
            s -> (Bool, Effects, LocalNetworkProbeOutcome?) in
            if s.machine.settled {
                return (false, Effects(), .cancelled)
            }
            s.continuation = continuation
            let step = s.machine.start()
            return (true, extractEffects(from: step, state: &s), nil)
        }
        if let outcome = preSettledOutcome {
            continuation.resume(returning: outcome)
            return
        }
        execute(effects)
        if shouldStartTransport {
            startTransport()
        }
    }

    func send(_ event: LocalNetworkProbeEvent) {
        let effects = state.withLock { s -> Effects in
            let step = s.machine.apply(event)
            return extractEffects(from: step, state: &s)
        }
        execute(effects)
    }

    func cancel() {
        let effects = state.withLock { s -> Effects in
            let step = s.machine.cancel()
            return extractEffects(from: step, state: &s)
        }
        execute(effects)
    }

    private func extractEffects(
        from step: LocalNetworkProbeMachine.Step,
        state s: inout State
    ) -> Effects {
        var effects = Effects()
        if step.cancelTimer || step.settle != nil {
            effects.cancelTimer = s.cancelActiveTimer
            s.cancelActiveTimer = nil
        }
        effects.armTimer = step.armTimer
        if let settlement = step.settle {
            effects.settlement = settlement
            effects.cleanups = s.cleanups
            s.cleanups.removeAll()
            effects.continuation = s.continuation
            s.continuation = nil
        }
        return effects
    }

    private func execute(_ effects: Effects) {
        effects.cancelTimer?()
        if let armed = effects.armTimer {
            let duration = timeouts.duration(for: armed.kind)
            let generation = armed.generation
            let cancelFn = scheduleAfter(duration) { [weak self] in
                self?.send(.timerFired(generation))
            }
            let dropImmediately = state.withLock { s -> Bool in
                guard !s.machine.settled, s.machine.activeTimer?.generation == generation else {
                    return true
                }
                s.cancelActiveTimer = cancelFn
                return false
            }
            if dropImmediately {
                cancelFn()
            }
        }
        for cleanup in effects.cleanups {
            cleanup()
        }
        if let settlement = effects.settlement {
            if settlement.markPrompted {
                markPrompted()
            }
            effects.continuation?.resume(returning: settlement.outcome)
        }
    }
}

private final class ObserverTokenBox: @unchecked Sendable {
    let tokens: [any NSObjectProtocol]
    init(_ tokens: [any NSObjectProtocol]) { self.tokens = tokens }
}

/// Runs an `NWConnection` probe on iOS/iPadOS after direct local candidates fail with I/O
/// to distinguish an unanswered first-run Local Network prompt from an actual denial
/// (`NWPath.unsatisfiedReason == .localNetworkDenied`), waiting for Allow or dismissal.
enum LocalNetworkDeniedProbe {
    static let defaultDirectPort: UInt16 = 7657
    static let promptedDefaultsKey = "app.solstone.spl.localNetworkPermissionPrompted"

    static func resolvedPort(_ port: UInt16) -> UInt16 {
        port == 0 ? defaultDirectPort : port
    }

    private static func hasPrompted() -> Bool {
        UserDefaults.standard.bool(forKey: promptedDefaultsKey)
    }

    private static func markPrompted() {
        UserDefaults.standard.set(true, forKey: promptedDefaultsKey)
    }

    static func mapPath(
        status: NWPath.Status,
        unsatisfiedReason: NWPath.UnsatisfiedReason
    ) -> LocalNetworkProbeEvent? {
        if status == .satisfied {
            return .pathSatisfied
        }
        if unsatisfiedReason == .localNetworkDenied {
            return .localNetworkDenied
        }
        return nil
    }

    static func mapState(
        _ state: NWConnection.State,
        currentPath: (status: NWPath.Status, unsatisfiedReason: NWPath.UnsatisfiedReason)?
    ) -> LocalNetworkProbeEvent? {
        switch state {
        case .waiting(let error):
            if currentPath?.unsatisfiedReason == .localNetworkDenied {
                return .localNetworkDenied
            }
            if case .dns(let dnsErr) = error, dnsErr == -65570 /* kDNSServiceErr_PolicyDenied */ {
                return .localNetworkDenied
            }
            return nil
        case .ready:
            return .pathSatisfied
        case .failed, .cancelled:
            return .terminalFailure
        default:
            return nil
        }
    }

    static func run(
        controller: LocalNetworkProbeController,
        attachLifecycle: @escaping (LocalNetworkProbeController) async -> Void,
        startTransport: @escaping (LocalNetworkProbeController) -> Void
    ) async -> LocalNetworkProbeOutcome {
        await withTaskCancellationHandler {
            await attachLifecycle(controller)
            return await withCheckedContinuation { continuation in
                controller.start(continuation: continuation) {
                    startTransport(controller)
                }
            }
        } onCancel: {
            controller.cancel()
        }
    }

    static func probe(
        host: String,
        port: UInt16,
        timeouts: LocalNetworkProbeTimeouts = LocalNetworkProbeTimeouts()
    ) async -> LocalNetworkProbeOutcome {
        guard let nwPort = NWEndpoint.Port(rawValue: resolvedPort(port)) else {
            return .notDenied
        }
        let queue = DispatchQueue(label: "app.solstone.spl.local-network-probe", qos: .utility)
        let controller = LocalNetworkProbeController(
            hasPrompted: hasPrompted(),
            timeouts: timeouts,
            scheduleAfter: { duration, fire in
                let timerTask = Task {
                    try? await Task.sleep(for: duration)
                    guard !Task.isCancelled else { return }
                    fire()
                }
                return { timerTask.cancel() }
            },
            markPrompted: { markPrompted() }
        )

        return await run(
            controller: controller,
            attachLifecycle: { controller in
                #if canImport(UIKit) && !os(watchOS)
                await MainActor.run {
                    let resignToken = NotificationCenter.default.addObserver(
                        forName: UIApplication.willResignActiveNotification,
                        object: nil,
                        queue: nil
                    ) { _ in
                        controller.send(.willResignActive)
                    }
                    let activeToken = NotificationCenter.default.addObserver(
                        forName: UIApplication.didBecomeActiveNotification,
                        object: nil,
                        queue: nil
                    ) { _ in
                        controller.send(.didBecomeActive)
                    }
                    let box = ObserverTokenBox([resignToken, activeToken])
                    let initiallyInactive = UIApplication.shared.applicationState != .active
                    controller.attachLifecycle(initiallyInactive: initiallyInactive) {
                        for token in box.tokens {
                            NotificationCenter.default.removeObserver(token)
                        }
                    }
                }
                #else
                controller.attachLifecycle(initiallyInactive: false) {}
                #endif
            },
            startTransport: { controller in
                let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
                connection.pathUpdateHandler = { path in
                    if let event = mapPath(status: path.status, unsatisfiedReason: path.unsatisfiedReason) {
                        controller.send(event)
                    }
                }
                connection.stateUpdateHandler = { state in
                    let current = connection.currentPath.map { ($0.status, $0.unsatisfiedReason) }
                    if let event = mapState(state, currentPath: current) {
                        controller.send(event)
                    }
                }
                let registered = controller.registerCleanup {
                    connection.stateUpdateHandler = nil
                    connection.pathUpdateHandler = nil
                    connection.cancel()
                }
                if registered {
                    connection.start(queue: queue)
                }
            }
        )
    }
}

/// Pairing ceremony client backed by shared Rust (`spl_pair_start` / `spl_pair_cancel`).
///
/// `pair(...)` returns a verified `StoredPairing` and NEVER writes to Keychain,
/// leaving ownership and mark confirmation (`HeldReplacement`) to `PairFlowCoordinator`.
public struct PairClient: Sendable {
    typealias StartHandler = @Sendable (PairStartRequest) throws -> PairStartResponse
    typealias CancelHandler = @Sendable (UInt64) -> Bool
    typealias LocalNetworkCheck = @Sendable (_ host: String, _ port: UInt16) async -> LocalNetworkProbeOutcome

    private let clientInfo: SPLClientInfo
    private let startHandler: StartHandler
    private let cancelHandler: CancelHandler
    private let localNetworkCheck: LocalNetworkCheck
    private let directDialStaggerMS: UInt64

    public init(clientInfo: SPLClientInfo) {
        self.init(
            clientInfo: clientInfo,
            startHandler: { req in
                try FFIBridge.callJSON(req, spl_pair_start)
            },
            cancelHandler: { opID in
                let resp: PairCancelResponse? = try? FFIBridge.callUnit {
                    spl_pair_cancel(opID)
                }
                return resp?.cancelled ?? false
            },
            localNetworkCheck: { host, port in
                await LocalNetworkDeniedProbe.probe(host: host, port: port)
            },
            directDialStaggerMS: 500
        )
    }

    init(
        clientInfo: SPLClientInfo,
        startHandler: @escaping StartHandler,
        cancelHandler: @escaping CancelHandler = { _ in false },
        localNetworkCheck: @escaping LocalNetworkCheck = { _, _ in .notDenied },
        directDialStaggerMS: UInt64 = 500
    ) {
        self.clientInfo = clientInfo
        self.startHandler = startHandler
        self.cancelHandler = cancelHandler
        self.localNetworkCheck = localNetworkCheck
        self.directDialStaggerMS = directDialStaggerMS
    }

    public func pair(
        pairURL: PairURL,
        deviceLabel: String,
        relayEndpoint: URL,
        now: Date = Date(),
        orderCandidates: @Sendable ([PairCandidate]) -> [PairCandidate] = { $0 }
    ) async throws -> StoredPairing {
        guard !deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PairError.csrBuildFailed
        }
        switch pairURL.kind {
        case .direct:
            return try await pairDirect(
                pairURL: pairURL,
                deviceLabel: deviceLabel,
                relayEndpoint: relayEndpoint,
                orderCandidates: orderCandidates
            )
        case .relay:
            return try await pairViaRelay(
                pairURL: pairURL,
                deviceLabel: deviceLabel,
                defaultRelayEndpoint: relayEndpoint
            )
        }
    }

    private func pairDirect(
        pairURL: PairURL,
        deviceLabel: String,
        relayEndpoint: URL,
        orderCandidates: @Sendable ([PairCandidate]) -> [PairCandidate]
    ) async throws -> StoredPairing {
        do {
            try pairURL.admitDirectCandidates()
        } catch {
            pairLog.notice("direct pair candidates rejected reason=\("invalid_candidate", privacy: .public) count=\(pairURL.candidates.count, privacy: .public)")
            throw PairError.directAddressNotLocal
        }
        let canonical = Self.coalesceCandidates(pairURL.candidates)
        let ordered = Self.validatedOrderedCandidates(
            requested: orderCandidates(canonical),
            canonical: canonical
        )
        var additional: [String: String] = [:]
        if let platform = clientInfo.platform {
            additional["platform"] = platform.rawValue
        }
        let directParams = PairStartDirectParamsRequest(
            candidates: ordered.map {
                PairStartDirectCandidateRequest(host: $0.address, port: $0.port)
            },
            nonceHex: CertChain.hex(pairURL.nonceBytes),
            caFPPrefixHex: CertChain.hex(pairURL.caFingerprintBytes)
        )

        var allowLocalNetworkRetry = true
        while true {
            let opID = PairOpIDGenerator.next()
            let request = PairStartRequest(
                opID: opID,
                direct: directParams,
                relay: nil,
                deviceLabel: deviceLabel,
                additionalFields: additional,
                staggerMS: directDialStaggerMS,
                strictHTTPS: true,
                skipEnroll: false
            )
            do {
                let resp = try await runCancellablePair(opID: opID, request: request)
                return try Self.makeStoredPairing(
                    from: resp,
                    defaultRelayEndpoint: relayEndpoint,
                    isDirect: true
                )
            } catch let error as SPLFFIError {
                switch await classifyDirectError(
                    error,
                    candidates: ordered,
                    allowLocalNetworkRetry: allowLocalNetworkRetry
                ) {
                case .retryOnceAfterLocalNetworkGrant:
                    allowLocalNetworkRetry = false
                    pairLog.notice("direct pair local network permission granted after wait; retrying once")
                    continue
                case .fail(let mapped):
                    throw mapped
                }
            }
        }
    }

    private func pairViaRelay(
        pairURL: PairURL,
        deviceLabel: String,
        defaultRelayEndpoint: URL
    ) async throws -> StoredPairing {
        let resolvedURL = pairURL.relayOrigin?.resolved(default: defaultRelayEndpoint) ?? defaultRelayEndpoint
        let canonicalOrigin: URL
        do {
            canonicalOrigin = try RelayEndpoint(resolvedURL).canonicalHTTPSOrigin()
        } catch {
            throw PairError.relayResponseInvalid(status: nil)
        }

        let opID = PairOpIDGenerator.next()
        var additional: [String: String] = [:]
        if let platform = clientInfo.platform {
            additional["platform"] = platform.rawValue
        }
        let request = PairStartRequest(
            opID: opID,
            direct: nil,
            relay: PairStartRelayParamsRequest(
                sHex: CertChain.hex(pairURL.sBytes),
                caFPSPKIHex: CertChain.hex(pairURL.caFingerprintBytes),
                relayOrigin: canonicalOrigin.absoluteString
            ),
            deviceLabel: deviceLabel,
            additionalFields: additional,
            staggerMS: nil,
            strictHTTPS: true,
            skipEnroll: false
        )

        do {
            let resp = try await runCancellablePair(opID: opID, request: request)
            return try Self.makeStoredPairing(
                from: resp,
                defaultRelayEndpoint: canonicalOrigin,
                isDirect: false
            )
        } catch let error as SPLFFIError {
            throw Self.mapRelayError(error)
        }
    }

    private func runCancellablePair(
        opID: UInt64,
        request: PairStartRequest
    ) async throws -> PairStartResponse {
        try Task.checkCancellation()
        let box = PairCancelBox(opID: opID, cancelFn: cancelHandler)
        let start = self.startHandler
        return try await withTaskCancellationHandler {
            try await FFIBridge.runBlocking {
                if box.isCancelled {
                    throw CancellationError()
                }
                defer { box.markFinished() }
                return try start(request)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private enum DirectErrorResolution {
        case retryOnceAfterLocalNetworkGrant
        case fail(Error)
    }

    private static func isLocalCandidate(_ candidate: PairCandidate) -> Bool {
        TunnelAddressClassifier.isRFC1918IPv4Literal(candidate.address)
            || TunnelAddressClassifier.isRFC6598IPv4Literal(candidate.address)
            || TunnelAddressClassifier.isIPv4LinkLocalLiteral(candidate.address)
    }

    private static func localProbeCandidate(
        for error: SPLFFIError,
        in candidates: [PairCandidate]
    ) -> (host: String, port: UInt16)? {
        if let outcomes = error.outcomes {
            guard !outcomes.contains(where: \.succeeded) else { return nil }
            guard let candidate = candidates.first(where: { candidate in
                isLocalCandidate(candidate) && outcomes.contains { outcome in
                    outcome.host == candidate.address
                        && LocalNetworkDeniedProbe.resolvedPort(outcome.port)
                            == LocalNetworkDeniedProbe.resolvedPort(candidate.port)
                        && outcome.errorCode == "io"
                }
            }) else {
                return nil
            }
            return (candidate.address, LocalNetworkDeniedProbe.resolvedPort(candidate.port))
        }
        guard error.code == "io",
              let candidate = candidates.first(where: isLocalCandidate) else {
            return nil
        }
        return (candidate.address, LocalNetworkDeniedProbe.resolvedPort(candidate.port))
    }

    private func classifyDirectError(
        _ error: SPLFFIError,
        candidates: [PairCandidate],
        allowLocalNetworkRetry: Bool
    ) async -> DirectErrorResolution {
        if error.code == "cancelled" {
            return .fail(CancellationError())
        }
        if error.code == "crypto" {
            return .fail(PairError.csrBuildFailed)
        }
        if error.httpStatus == 410 {
            return .fail(PairError.nonceExpired)
        }
        // Precedence: pairingWindowClosed > lanCAFingerprintMismatch > localNetworkDenied
        if error.windowClosed == true
            || error.code == "pair_window_closed"
            || error.alertCode == 116 {
            return .fail(PairError.pairingWindowClosed)
        }
        if error.code == "pairing" {
            let lower = error.message.lowercased()
            if lower.contains("instance") || lower.contains("pinned") {
                return .fail(PairError.directInstanceMismatch)
            }
            return .fail(PairError.lanResponseInvalid(status: error.httpStatus))
        }
        if let status = error.httpStatus {
            if (400...499).contains(status) {
                return .fail(PairError.lanResponseInvalid(status: status))
            }
            if (500...599).contains(status) {
                return .fail(PairError.lanRequestFailed(underlying: nil))
            }
            return .fail(PairError.lanResponseInvalid(status: status))
        }
        let sawCAMismatch = error.code == "unknown_journal"
            || (error.outcomes?.contains { $0.errorCode == "unknown_journal" } == true)
        if sawCAMismatch {
            return .fail(candidates.count == 1
                ? PairError.lanCAFingerprintMismatch
                : PairError.lanCandidatesExhausted(sawCAFingerprintMismatch: true))
        }
        if let target = Self.localProbeCandidate(for: error, in: candidates) {
            switch await localNetworkCheck(target.host, target.port) {
            case .cancelled:
                return .fail(CancellationError())
            case .denied:
                return .fail(PairError.localNetworkDenied)
            case .grantedAfterWait:
                if allowLocalNetworkRetry {
                    return .retryOnceAfterLocalNetworkGrant
                }
            case .notDenied:
                break
            }
        }
        if candidates.count == 1 {
            if error.code == "http" || error.code == "json" {
                return .fail(PairError.lanResponseInvalid(status: nil))
            }
            return .fail(PairError.lanRequestFailed(underlying: error))
        }
        return .fail(PairError.lanCandidatesExhausted(sawCAFingerprintMismatch: false))
    }

    private static func mapRelayError(_ error: SPLFFIError) -> Error {
        if error.code == "cancelled" {
            return CancellationError()
        }
        if error.code == "crypto" {
            return PairError.csrBuildFailed
        }
        if error.httpStatus == 410 {
            return PairError.nonceExpired
        }
        if error.windowClosed == true
            || error.code == "pair_window_closed"
            || error.code == "relay_pair_window_closed"
            || error.relayError == "pair_window_closed"
            || error.relayError == "unauthorized"
            || error.alertCode == 116 {
            return PairError.pairingWindowClosed
        }
        if error.code == "unknown_journal" {
            return PairError.lanCAFingerprintMismatch
        }
        if error.code == "pairing" {
            let lower = error.message.lowercased()
            if lower.contains("relay bootstrap") || lower.contains("relay_access") {
                return PairError.relayAccessInvalid
            }
            if lower.contains("instance") || lower.contains("pinned") {
                return PairError.relayInstanceMismatch
            }
            return PairError.relayResponseInvalid(status: error.httpStatus)
        }
        if let status = error.httpStatus {
            if status == 401 || status == 403 || status == 409 {
                return PairError.attestationRejected(status: status)
            }
            if (400...499).contains(status) {
                return PairError.relayResponseInvalid(status: status)
            }
            if (500...599).contains(status) {
                return PairError.relayRequestFailed(underlying: nil)
            }
        }
        return PairError.relayRequestFailed(underlying: error)
    }

    private static func makeStoredPairing(
        from response: PairStartResponse,
        defaultRelayEndpoint: URL,
        isDirect: Bool
    ) throws -> StoredPairing {
        let cred = response.credential
        let fingerprint: String
        if let rustFP = try? CertChain.fingerprints(fromPEM: [cred.clientCertPEM]).first {
            fingerprint = rustFP
        } else if let cert = try? CertChain.certificates(fromPEM: cred.clientCertPEM).first {
            fingerprint = "sha256:\(CertChain.sha256Fingerprint(of: cert))"
        } else {
            throw isDirect ? PairError.lanResponseInvalid(status: nil) : PairError.relayResponseInvalid(status: nil)
        }

        var localEndpoints: [LocalEndpoint] = (cred.localEndpoints ?? []).compactMap { entry in
            guard let host = entry.resolvedHost, !host.isEmpty else { return nil }
            return LocalEndpoint(host: host, port: entry.port, scope: entry.scope ?? "")
        }
        if localEndpoints.isEmpty {
            localEndpoints = cred.endpoints.map {
                LocalEndpoint(host: $0.host, port: Int($0.port), scope: "")
            }
        }
        if let winner = response.winningEndpoint {
            let winPort = Int(winner.port)
            let existingScope = localEndpoints.first {
                $0.host == winner.host && $0.port == winPort
            }?.scope
            localEndpoints.removeAll {
                $0.host == winner.host && $0.port == winPort
            }
            localEndpoints.insert(
                LocalEndpoint(host: winner.host, port: winPort, scope: existingScope ?? ""),
                at: 0
            )
        }

        let relayEnrollment: RelayEnrollment
        let relayEndpointString: String
        if response.relayAccessRejected != nil {
            pairLog.notice("relay access rejected on direct pair; storing unavailable")
            relayEnrollment = .unavailable
            relayEndpointString = defaultRelayEndpoint.absoluteString
        } else if let token = cred.deviceToken, !token.isEmpty {
            let expiresAt = cred.deviceTokenExpiresAt.map { Self.formatRFC3339(unixSeconds: $0) }
            relayEnrollment = .enrolled(deviceToken: token, expiresAt: expiresAt)
            if let origin = cred.relayOrigin,
               let originURL = URL(string: origin),
               let canonical = try? RelayEndpoint(originURL).canonicalHTTPSOrigin() {
                relayEndpointString = canonical.absoluteString
            } else {
                relayEndpointString = defaultRelayEndpoint.absoluteString
            }
        } else {
            relayEnrollment = .unavailable
            relayEndpointString = defaultRelayEndpoint.absoluteString
        }

        return StoredPairing(
            instanceID: cred.instanceID,
            homeLabel: cred.homeLabel,
            relayEndpoint: relayEndpointString,
            fingerprint: fingerprint,
            clientCertPEM: cred.clientCertPEM,
            clientKeyPEM: cred.clientKeyPEM,
            caChainPEM: Self.joinPEMChain(cred.caChainPEM),
            relayEnrollment: relayEnrollment,
            localEndpoints: localEndpoints,
            pairedAt: Date()
        )
    }

    static func coalesceCandidates(_ candidates: [PairCandidate]) -> [PairCandidate] {
        var seen: Set<PairCandidate> = []
        var result: [PairCandidate] = []
        result.reserveCapacity(candidates.count)
        for candidate in candidates where !seen.contains(candidate) {
            seen.insert(candidate)
            result.append(candidate)
        }
        return result
    }

    static func validatedOrderedCandidates(
        requested: [PairCandidate],
        canonical: [PairCandidate]
    ) -> [PairCandidate] {
        let canonicalCounts = candidateCounts(canonical)
        let requestedCounts = candidateCounts(requested)
        guard requestedCounts == canonicalCounts else {
            pairLog.notice(
                "direct pair candidate order rejected reason=\("invalid_permutation", privacy: .public) input_count=\(canonical.count, privacy: .public) output_count=\(requested.count, privacy: .public) using=\("candidate_link_order", privacy: .public)"
            )
            return canonical
        }
        return requested
    }

    private static func candidateCounts(_ candidates: [PairCandidate]) -> [PairCandidate: Int] {
        var counts: [PairCandidate: Int] = [:]
        for candidate in candidates {
            counts[candidate, default: 0] += 1
        }
        return counts
    }

    private static func joinPEMChain(_ chain: [String]) -> String {
        chain.map { pem in
            pem.hasSuffix("\n") ? pem : "\(pem)\n"
        }.joined()
    }

    private static func formatRFC3339(unixSeconds: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unixSeconds)))
    }
}
