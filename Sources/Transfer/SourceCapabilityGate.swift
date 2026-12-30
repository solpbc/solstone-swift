// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated private let sourceCapabilityGateLog = Logger(subsystem: "app.solstone.swift", category: "transfer")

/// Holds one source's items until the paired journal lists that source's capability. A failed
/// read is not "not listed". Other sources are not held.
actor SourceCapabilityGate: TransferSourceGate {
    nonisolated enum Capability: Equatable, Sendable {
        case unknown
        case listed
        case notListed
    }

    let sourceKey: String
    let capabilityName: String
    private let read: @Sendable (TransferResolvedEndpoint) async -> JournalStatusReport
    private let isCurrent: @Sendable (TransferResolvedEndpoint) async -> Bool
    private let retryDelay: Duration
    private let logRead: @Sendable (Capability) -> Void
    private var held = false
    private var wake: (@Sendable () async -> Void)?
    private var publish: (@Sendable (Capability) -> Void)?
    private var onJournalChange: (@Sendable () -> Void)?
    private var endpoint: TransferResolvedEndpoint?
    private var capability: Capability = .unknown
    private var generation: UInt64 = 0
    private var reading = false
    private var retryScheduled = false
    private var journal: (identity: String?, version: String?) = (nil, nil)

    init(
        sourceKey: String,
        capability: String,
        read: @escaping @Sendable (TransferResolvedEndpoint) async -> JournalStatusReport,
        isCurrent: @escaping @Sendable (TransferResolvedEndpoint) async -> Bool = { _ in true },
        retryDelay: Duration = .seconds(30),
        logRead: (@Sendable (Capability) -> Void)? = nil
    ) {
        self.sourceKey = sourceKey
        self.capabilityName = capability
        self.read = read
        self.isCurrent = isCurrent
        self.retryDelay = retryDelay
        self.logRead = logRead ?? { result in
            if result == .unknown {
                sourceCapabilityGateLog.notice("\(sourceKey, privacy: .public) capability read failed")
            }
        }
    }

    /// `journalChanged` runs when the paired journal's identity or version changes, and not when
    /// only the endpoint moves, such as on a reconnect.
    func connect(
        wake: @escaping @Sendable () async -> Void,
        publish: @escaping @Sendable (Capability) -> Void,
        journalChanged: (@Sendable () -> Void)? = nil
    ) {
        self.wake = wake
        self.publish = publish
        self.onJournalChange = journalChanged
    }

    func admits(manifest: TransferManifest, endpoint: TransferResolvedEndpoint) async -> Bool {
        guard manifest.sourceKey == self.sourceKey else { return true }
        guard !self.held else { return false }
        return self.capability(at: endpoint) == .listed
    }

    /// A source can suspend dispatch while it checks which queued files to cancel.
    func hold(_ held: Bool) async {
        guard held != self.held else { return }
        self.held = held
        if !held { await self.wake?() }
    }

    /// What the journal at `endpoint` said, as `admits` reads it: a new endpoint starts over,
    /// and while it is unknown one read starts.
    func capability(at endpoint: TransferResolvedEndpoint) -> Capability {
        if self.endpoint != endpoint {
            self.endpoint = endpoint
            self.reset()
        }
        if self.capability == .unknown {
            self.startRead()
        }
        return self.capability
    }

    func journalChanged(identity: String?, version: String?) async {
        guard identity != self.journal.identity || version != self.journal.version else { return }
        self.journal = (identity, version)
        self.reset()
        self.onJournalChange?()
        await self.wake?()
    }

    private func reset() {
        self.generation &+= 1
        self.reading = false
        self.retryScheduled = false
        self.set(.unknown)
    }

    private func set(_ capability: Capability) {
        guard self.capability != capability else { return }
        self.capability = capability
        self.publish?(capability)
    }

    private func startRead() {
        guard !self.reading, !self.retryScheduled, let endpoint = self.endpoint else { return }
        self.reading = true
        let generation = self.generation
        let read = self.read
        Task {
            let report = await read(endpoint)
            await self.finishRead(report, endpoint: endpoint, generation: generation)
        }
    }

    private func finishRead(_ report: JournalStatusReport, endpoint: TransferResolvedEndpoint, generation: UInt64) async {
        guard generation == self.generation, endpoint == self.endpoint else { return }
        let current = await self.isCurrent(endpoint)
        guard generation == self.generation, endpoint == self.endpoint else { return }
        self.reading = false
        guard current else {
            self.scheduleRetry()
            return
        }
        switch report {
        case .failed:
            self.logRead(.unknown)
            self.scheduleRetry()
        case .read:
            let result: Capability = report.lists(self.capabilityName) ? .listed : .notListed
            self.logRead(result)
            self.set(result)
            if result == .listed { await self.wake?() }
        }
    }

    private func scheduleRetry() {
        guard !self.retryScheduled else { return }
        self.retryScheduled = true
        let delay = self.retryDelay
        let generation = self.generation
        Task {
            try? await Task.sleep(for: delay)
            await self.retryFired(generation: generation)
        }
    }

    private func retryFired(generation: UInt64) async {
        guard generation == self.generation else { return }
        self.retryScheduled = false
        await self.wake?()
    }
}
