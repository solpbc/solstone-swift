// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL

@MainActor
public protocol Transporting: Sendable {
    var connectionMode: ConnectionMode? { get }
    var generationSnapshot: TransportGenerationSnapshot { get }

    func connect(
        candidates: [TransportEndpoint],
        onDisconnect: @Sendable @escaping (Error?) -> Void,
        onStageChange: @Sendable @escaping (TransportStage) -> Void
    ) async throws -> Int

    func disconnect() async
    func inboundActivitySnapshot() async -> UInt64
    /// Whether a connection to the port `connect` returned still arrives in this app.
    func servesLoopbackPort(_ port: Int) async -> Bool
    /// Whether `servesLoopbackPort(_:)` already retries a transient miss once itself.
    var retriesLoopbackPortCheck: Bool { get }
    /// Whether the app is in the background, where nothing shows the connection and its
    /// keepalive can ping far less often. Holds for the current connection and later ones.
    func setInBackground(_ inBackground: Bool) async
}

public extension Transporting {
    func servesLoopbackPort(_ port: Int) async -> Bool { true }
    var retriesLoopbackPortCheck: Bool { false }
}

public struct TransportGenerationSnapshot: Sendable, Equatable {
    public let currentGeneration: UInt64
    public let activeGeneration: UInt64?
    public let lastClosedGeneration: UInt64?

    public init(currentGeneration: UInt64, activeGeneration: UInt64?, lastClosedGeneration: UInt64?) {
        self.currentGeneration = currentGeneration
        self.activeGeneration = activeGeneration
        self.lastClosedGeneration = lastClosedGeneration
    }
}

public enum TransportStage: Sendable, Equatable {
    case preparingCandidates
    case racing
    case awaitingBroker
    case tlsHandshaking
    case muxReady
    case loopbackReady(port: Int)
    case failed(String)
    case attemptEvent(TunnelAttemptEvent)
    case attemptUpdatesFinished
    case attemptUpdatesUnavailable
    case unknownJournal(UnknownJournalSighting)
}
