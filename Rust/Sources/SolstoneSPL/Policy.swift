// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Network

public struct KeepalivePolicy: Sendable, Equatable {
    public let interval: Duration
    public let missedLimit: Int
    public let deferralLimit: Duration
    public let runsOnRelayPath: Bool

    public init(
        interval: Duration = .milliseconds(500),
        missedLimit: Int = 3,
        deferralLimit: Duration = .seconds(30),
        runsOnRelayPath: Bool = false
    ) {
        self.interval = interval
        self.missedLimit = missedLimit
        self.deferralLimit = deferralLimit
        self.runsOnRelayPath = runsOnRelayPath
    }
}

public struct RacePolicy: Sendable, Equatable {
    public let stagger: Duration
    public let loserGrace: Duration
    public let budget: Duration
    public let directConnectTimeout: Duration
    public let relayOpenTimeout: Duration
    public let heldRelayTimeout: Duration

    public init(
        stagger: Duration = .milliseconds(50),
        loserGrace: Duration = .milliseconds(250),
        budget: Duration = .seconds(15),
        directConnectTimeout: Duration = .seconds(5),
        relayOpenTimeout: Duration = .seconds(12),
        heldRelayTimeout: Duration = .seconds(600)
    ) {
        self.stagger = stagger
        self.loserGrace = loserGrace
        self.budget = budget
        self.directConnectTimeout = directConnectTimeout
        self.relayOpenTimeout = relayOpenTimeout
        self.heldRelayTimeout = heldRelayTimeout
    }
}

public struct ProbeWatchdogPolicy: Sendable, Equatable {
    public let healthyInterval: Duration
    public let degradedInterval: Duration
    public let silentFailureLimit: Int
    public let activeInboundFailureLimit: Int
    public let forcedReconnectDegradedIntervalCap: Duration
    public let jitterRange: ClosedRange<Double>

    public init(
        healthyInterval: Duration,
        degradedInterval: Duration = .seconds(5),
        silentFailureLimit: Int = 3,
        activeInboundFailureLimit: Int = 6,
        forcedReconnectDegradedIntervalCap: Duration = .seconds(120),
        jitterRange: ClosedRange<Double> = 0.75...1.25
    ) {
        self.healthyInterval = healthyInterval
        self.degradedInterval = degradedInterval
        self.silentFailureLimit = silentFailureLimit
        self.activeInboundFailureLimit = activeInboundFailureLimit
        self.forcedReconnectDegradedIntervalCap = forcedReconnectDegradedIntervalCap
        self.jitterRange = jitterRange
    }
}

public struct SessionPolicy: Sendable, Equatable {
    public let race: RacePolicy
    public let keepalive: KeepalivePolicy
    public let returnsToBetterPath: Bool

    public init(
        race: RacePolicy = RacePolicy(),
        keepalive: KeepalivePolicy = KeepalivePolicy(),
        returnsToBetterPath: Bool = false
    ) {
        self.race = race
        self.keepalive = keepalive
        self.returnsToBetterPath = returnsToBetterPath
    }
}

public enum ProbeHealth: Sendable, Equatable {
    case unknown
    case healthy
    case degraded
}

public enum ProbeAction: Sendable, Equatable {
    case none
    case reconnect
}

public struct ProbeWatchdogVerdict: Sendable, Equatable {
    public let health: ProbeHealth
    public let action: ProbeAction
    public let nextInterval: Duration

    init(health: ProbeHealth, action: ProbeAction, nextInterval: Duration) {
        self.health = health
        self.action = action
        self.nextInterval = nextInterval
    }
}

public struct ProbeWatchdog: Sendable {
    private let policy: ProbeWatchdogPolicy
    private let random: @Sendable (ClosedRange<Double>) -> Double
    private var consecutiveFailures = 0
    private var consecutiveForcedReconnects = 0

    public init(
        policy: ProbeWatchdogPolicy,
        random: @escaping @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) {
        self.policy = policy
        self.random = random
    }

    public mutating func noteConnectionEstablished() {
        consecutiveFailures = 0
    }

    public mutating func evaluate(
        probeSucceeded: Bool,
        inboundAdvanced: Bool,
        activeLocalTransfers: Int
    ) -> ProbeWatchdogVerdict {
        if probeSucceeded {
            consecutiveFailures = 0
            consecutiveForcedReconnects = 0
            return ProbeWatchdogVerdict(
                health: .healthy,
                action: .none,
                nextInterval: jitteredDuration(
                    policy.healthyInterval,
                    range: policy.jitterRange,
                    random: random
                )
            )
        }

        consecutiveFailures += 1
        let failureLimit = inboundAdvanced ? policy.activeInboundFailureLimit : policy.silentFailureLimit
        let shouldReconnect = consecutiveFailures >= failureLimit
        let health: ProbeHealth = consecutiveFailures >= 2 ? .degraded : .unknown

        if shouldReconnect {
            consecutiveFailures = 0
            consecutiveForcedReconnects += 1
        }

        return ProbeWatchdogVerdict(
            health: health,
            action: shouldReconnect ? .reconnect : .none,
            nextInterval: intervalForFailedProbe()
        )
    }

    private func intervalForFailedProbe() -> Duration {
        if consecutiveFailures == 0 {
            return jitteredDuration(
                policy.healthyInterval,
                range: policy.jitterRange,
                random: random
            )
        }
        return jitteredDuration(
            degradedInterval(),
            range: policy.jitterRange,
            random: random
        )
    }

    private func degradedInterval() -> Duration {
        var interval = policy.degradedInterval
        for _ in 0..<consecutiveForcedReconnects {
            interval = minDuration(scaledDuration(interval, by: 2), policy.forcedReconnectDegradedIntervalCap)
        }
        return minDuration(interval, policy.forcedReconnectDegradedIntervalCap)
    }
}

public struct ReconnectBackoff: Sendable {
    public struct Step: Sendable, Equatable {
        public let attempt: Int
        public let delay: Duration
    }

    public enum Schedule: Sendable, Equatable {
        case table([Duration])
        case exponential(initial: Duration, multiplier: Double, cap: Duration)

        public static let defaultTable: [Duration] = [
            .seconds(1),
            .seconds(5),
            .seconds(10),
            .seconds(30),
        ]

        public static let `default`: Schedule = .table(defaultTable)

        func delay(forAttempt attempt: Int) -> Duration {
            let clampedAttempt = max(attempt, 1)
            switch self {
            case .table(let table):
                guard !table.isEmpty else {
                    return .seconds(0)
                }
                let index = min(clampedAttempt - 1, table.count - 1)
                return table[index]
            case .exponential(let initial, let multiplier, let cap):
                var delay = initial
                if clampedAttempt > 1 {
                    for _ in 2...clampedAttempt {
                        delay = minDuration(scaledDuration(delay, by: multiplier), cap)
                    }
                }
                return delay
            }
        }
    }

    public static let defaultJitterRange = 0.75...1.25

    private let schedule: Schedule
    private let jitterRange: ClosedRange<Double>
    private let random: @Sendable (ClosedRange<Double>) -> Double
    private var nextAttempt = 1

    public init(
        schedule: Schedule = .default,
        jitterRange: ClosedRange<Double> = defaultJitterRange,
        random: @escaping @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) {
        self.schedule = schedule
        self.jitterRange = jitterRange
        self.random = random
    }

    public mutating func reset() {
        nextAttempt = 1
    }

    public mutating func nextDelay() -> Step {
        let attempt = nextAttempt
        nextAttempt += 1
        return Step(
            attempt: attempt,
            delay: jitteredDuration(
                schedule.delay(forAttempt: attempt),
                range: jitterRange,
                random: random
            )
        )
    }
}

enum TunnelAddressClassifier {
    static func isIPv6ULA(_ host: String) -> Bool {
        var normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("["), normalized.hasSuffix("]") {
            normalized.removeFirst()
            normalized.removeLast()
        }
        if let zoneIndex = normalized.firstIndex(of: "%") {
            normalized = String(normalized[..<zoneIndex])
        }
        guard let address = IPv6Address(normalized), let firstByte = address.rawValue.first else {
            return false
        }
        return firstByte & 0xfe == 0xfc
    }

    static func isRFC1918IPv4Literal(_ host: String) -> Bool {
        guard let octets = ipv4Octets(host) else {
            return false
        }
        switch (octets[0], octets[1]) {
        case (10, _), (172, 16...31), (192, 168):
            return true
        default:
            return false
        }
    }

    static func isRFC6598IPv4Literal(_ host: String) -> Bool {
        guard let octets = ipv4Octets(host) else {
            return false
        }
        return octets[0] == 100 && 64...127 ~= octets[1]
    }

    static func isIPv4LoopbackLiteral(_ host: String) -> Bool {
        guard let octets = ipv4Octets(host) else {
            return false
        }
        return octets[0] == 127
    }

    static func isIPv4LinkLocalLiteral(_ host: String) -> Bool {
        guard let octets = ipv4Octets(host) else {
            return false
        }
        return octets[0] == 169 && octets[1] == 254
    }

    static func isValidDirectDialAddressLiteral(_ host: String) -> Bool {
        guard let octets = ipv4Octets(host) else {
            return false
        }
        return octets[0] != 0 && octets[0] < 224
    }

    private static func ipv4Octets(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.map { Int($0) }
        guard octets.allSatisfy({ $0 != nil }) else {
            return nil
        }
        let values = octets.compactMap(\.self)
        guard values.count == 4, values.allSatisfy({ 0...255 ~= $0 }) else {
            return nil
        }
        return values
    }
}

public enum CandidateOrdering {
    public static func sorted(
        _ endpoints: [TransportEndpoint],
        preferredEndpoint: TransportEndpoint? = nil
    ) -> [TransportEndpoint] {
        endpoints.enumerated()
            .sorted { lhs, rhs in
                let leftPreferred = lhs.element == preferredEndpoint ? 0 : 1
                let rightPreferred = rhs.element == preferredEndpoint ? 0 : 1
                if leftPreferred != rightPreferred {
                    return leftPreferred < rightPreferred
                }
                let leftRank = rank(lhs.element)
                let rightRank = rank(rhs.element)
                if leftRank == rightRank {
                    return lhs.offset < rhs.offset
                }
                return leftRank < rightRank
            }
            .map(\.element)
    }

    static func rank(_ endpoint: TransportEndpoint) -> Int {
        switch endpoint {
        case .lan(let host, _, _, _):
            if TunnelAddressClassifier.isRFC1918IPv4Literal(host), !endpoint.unpinnedInterface {
                return 0
            }
            if TunnelAddressClassifier.isIPv6ULA(host) {
                return 1
            }
            if TunnelAddressClassifier.isRFC1918IPv4Literal(host), endpoint.unpinnedInterface {
                return 3
            }
            return 2
        case .relay:
            return 4
        }
    }
}

func jitteredDuration(
    _ duration: Duration,
    range: ClosedRange<Double>,
    random: @Sendable (ClosedRange<Double>) -> Double
) -> Duration {
    scaledDuration(duration, by: random(range))
}

func scaledDuration(_ duration: Duration, by multiplier: Double) -> Duration {
    let components = duration.components
    let nanoseconds = Double(components.seconds) * 1_000_000_000
        + Double(components.attoseconds) / 1_000_000_000
    return .nanoseconds(Int64((nanoseconds * multiplier).rounded()))
}

func minDuration(_ lhs: Duration, _ rhs: Duration) -> Duration {
    lhs <= rhs ? lhs : rhs
}
