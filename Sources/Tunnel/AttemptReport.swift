// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL

/// The network a connect attempt started on. The raw values are stored and exported.
nonisolated enum AttemptNetwork: String, Codable, Sendable {
    case wifi
    case cellular
    case other
    /// No path had been reported yet.
    case unknown
}

/// Why an attempt failed, as case names only: an error's payload can carry free text.
nonisolated enum AttemptFailure: Equatable, Sendable {
    /// The dial finished, but the pairing or relay access it dialed with had changed meanwhile.
    case rejected
    /// `session` names the transport's own error. `TunnelError` folds "the journal refused" and
    /// "no route" into `unreachable`, and this keeps them apart.
    case error(tunnel: String, session: String?)

    var code: String {
        switch self {
        case .rejected:
            "rejected"
        case .error(let tunnel, let session):
            session.map { "\(tunnel) session=\($0)" } ?? tunnel
        }
    }
}

/// How a connect attempt ended.
nonisolated enum AttemptOutcome: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case connected
        case deadline
        case failed
        case cancelled
        case abandoned
    }

    case connected
    /// The connect watchdog cut the attempt off.
    case deadline
    case failed(AttemptFailure)
    case cancelled(by: DisconnectReason)
    /// A newer attempt began while this one was still open.
    case abandoned

    var kind: Kind {
        switch self {
        case .connected: .connected
        case .deadline: .deadline
        case .failed: .failed
        case .cancelled: .cancelled
        case .abandoned: .abandoned
        }
    }

    /// Whether the attempt ran out of time or failed, rather than being ended on purpose.
    var isFailure: Bool {
        switch self {
        case .deadline, .failed: true
        case .connected, .cancelled, .abandoned: false
        }
    }

    /// A fixed code, not prose: it reads the same in every language.
    var code: String {
        switch self {
        case .connected, .deadline, .abandoned:
            self.kind.rawValue
        case .failed(let failure):
            "\(self.kind.rawValue) \(failure.code)"
        case .cancelled(let reason):
            "\(self.kind.rawValue) by=\(reason.rawValue)"
        }
    }
}

/// One finished connect attempt. Built once, when the attempt ends, and never changed after.
nonisolated struct AttemptReport: Equatable, Sendable {
    struct Candidate: Equatable, Sendable {
        let ordinal: Int
        let route: TunnelAttemptRoute
        let address: String?
        let phase: TunnelAttemptPhase
    }

    let epoch: UInt64
    let startedAt: Date
    /// When the last dial began; nil when the attempt ended before it dialed.
    let dialStartedAt: Date?
    let endedAt: Date
    /// Above 1 when a relay auth challenge made the attempt dial again. The dial's start, the
    /// dialed count and the candidates then describe the last dial.
    let dialCount: Int
    let dialedCount: Int
    /// How many dialed routes had reported by the end. A failure is a report too, so this does not
    /// say anything answered. It can exceed `candidates`, which keeps only the first few.
    let reportedCount: Int
    let network: AttemptNetwork
    let outcome: AttemptOutcome
    /// The first few routes that had reported by the end, in ordinal order.
    let candidates: [Candidate]

    var selectedOrdinal: Int? {
        self.candidates.first {
            if case .selected = $0.phase { return true }
            return false
        }?.ordinal
    }

    /// One fact per line. The log line and the snapshot blocks both come from here.
    func detailLines(formatter: DateFormatter) -> [String] {
        let ended = formatter.string(from: self.endedAt)
        var lines = [AppStrings.ios_tunnel_attempt_started(formatter.string(from: self.startedAt))]
        if let dialStartedAt {
            lines.append(AppStrings.ios_tunnel_attempt_dialstarted(formatter.string(from: dialStartedAt)))
        } else {
            lines.append(AppStrings.ios_tunnel_attempt_notdialed())
        }
        lines.append(AppStrings.ios_tunnel_attempt_ended(ended))
        lines.append(AppStrings.ios_tunnel_attempt_outcome(self.outcome.code))
        lines.append(AppStrings.ios_tunnel_attempt_network(self.network.rawValue))
        if self.dialStartedAt != nil {
            lines.append(AppStrings.ios_tunnel_attempt_routesheard(String(self.reportedCount), String(self.dialedCount)))
        }
        if self.dialCount > 1 {
            lines.append(AppStrings.ios_tunnel_attempt_dialcount(String(self.dialCount)))
        }
        if self.dialStartedAt != nil, self.reportedCount == 0 {
            lines.append(AppStrings.ios_tunnel_attempt_noneheard(ended))
        }
        for candidate in self.candidates {
            lines.append(AppStrings.ios_tunnel_attempt_candidate(
                String(candidate.ordinal),
                candidate.route.diagnosticLabel,
                candidate.address.map { " → \($0)" } ?? "",
                candidate.phase.diagnosticLabel
            ))
        }
        return lines
    }
}

nonisolated extension TunnelAttemptRoute {
    var diagnosticLabel: String {
        switch self {
        case .directPinned: AppStrings.ios_tunnel_route()
        case .directUnpinned: AppStrings.ios_tunnel_route2()
        case .relay: "relay"
        }
    }
}

nonisolated extension TunnelAttemptPhase {
    var diagnosticLabel: String {
        switch self {
        case .started: AppStrings.ios_tunnel_phase4()
        case .waitingForBroker: AppStrings.ios_tunnel_phase7()
        case .transportReady: AppStrings.ios_tunnel_phase5()
        case .selected: AppStrings.ios_tunnel_phase3()
        case .failed(let failure, _): AppStrings.ios_tunnel_phase2("\(String(describing: failure))")
        case .cancelled: AppStrings.ios_tunnel_phase()
        }
    }
}

nonisolated extension TunnelError {
    /// The case alone, without the text `unknown` carries.
    var caseName: String {
        switch self {
        case .revoked: "revoked"
        case .refusalsExhausted: "refusalsExhausted"
        case .tlsHandshakeFailed: "tlsHandshakeFailed"
        case .muxTeardown: "muxTeardown"
        case .unreachable: "unreachable"
        case .unknown: "unknown"
        }
    }
}

nonisolated extension SessionError {
    /// The case alone, without the text some cases carry.
    var caseName: String {
        switch self {
        case .unreachable: "unreachable"
        case .tlsFailed: "tlsFailed"
        case .revoked: "revoked"
        case .refused: "refused"
        case .certificateUnknown: "certificateUnknown"
        case .unknownJournal: "unknownJournal"
        case .refusalsExhausted: "refusalsExhausted"
        case .authRefreshRequired: "authRefreshRequired"
        case .notEntitled: "notEntitled"
        case .notConnected: "notConnected"
        case .directKeepaliveMissed: "directKeepaliveMissed"
        case .relayKeepaliveMissed: "relayKeepaliveMissed"
        case .transportFailed: "transportFailed"
        case .inboundClosed: "inboundClosed"
        }
    }
}
