// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import SwiftUI

nonisolated enum SocialJoinCardKind: Equatable, Sendable {
    case needsUpdate
    case notReady
}

nonisolated enum SocialJoinCardStatusNotice: Equatable, Sendable {
    case needsUpdate
    case stillNeedsUpdate
    case notReady
    case stillNotReady
    case unreachable
}

nonisolated enum SocialJoinProbeMode: Equatable, Sendable {
    case explicitJoin
    case normalOpen
}

nonisolated enum SocialJoinGatePhase: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case loadWeb(path: String)
    case waitingForConnection(mode: SocialJoinProbeMode, spaceRef: String)
    case probingInitial(mode: SocialJoinProbeMode, spaceRef: String)
    case initialProbeUnreachable(mode: SocialJoinProbeMode, spaceRef: String)
    case heldCard(
        kind: SocialJoinCardKind,
        spaceRef: String,
        isChecking: Bool,
        notice: SocialJoinCardStatusNotice?
    )

    var webPath: String? {
        if case .loadWeb(let path) = self { return path }
        return nil
    }

    var activeExplicitJoinSpaceRef: String? {
        switch self {
        case .waitingForConnection(.explicitJoin, let ref),
             .probingInitial(.explicitJoin, let ref),
             .initialProbeUnreachable(.explicitJoin, let ref),
             .heldCard(_, let ref, _, _):
            ref
        case .loadWeb,
             .waitingForConnection(.normalOpen, _),
             .probingInitial(.normalOpen, _),
             .initialProbeUnreachable(.normalOpen, _):
            nil
        }
    }

    var description: String {
        switch self {
        case .loadWeb:
            "SocialJoinGatePhase.loadWeb(<redacted>)"
        case .waitingForConnection(let mode, _):
            "SocialJoinGatePhase.waitingForConnection(mode: \(mode), spaceRef: <redacted>)"
        case .probingInitial(let mode, _):
            "SocialJoinGatePhase.probingInitial(mode: \(mode), spaceRef: <redacted>)"
        case .initialProbeUnreachable(let mode, _):
            "SocialJoinGatePhase.initialProbeUnreachable(mode: \(mode), spaceRef: <redacted>)"
        case .heldCard(let kind, _, let isChecking, let notice):
            "SocialJoinGatePhase.heldCard(kind: \(kind), spaceRef: <redacted>, isChecking: \(isChecking), notice: \(String(describing: notice)))"
        }
    }

    var debugDescription: String { self.description }
}

/// Drives the paired-journal capability check and held-invite overlay state inside `InAppJournalView`.
@MainActor
@Observable
final class SocialJoinGateModel {
    struct OpenKey: Equatable, Hashable, Sendable {
        let openID: UUID?
        let path: String
        let socialJoinRequestID: UUID?
    }

    private(set) var phase: SocialJoinGatePhase = .loadWeb(path: "/")
    private(set) var activeOpenKey: OpenKey?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var probeGeneration: UInt64 = 0
    @ObservationIgnored private let announce: @MainActor (String) -> Void

    init(
        announce: @escaping @MainActor (String) -> Void = { text in
            AccessibilityNotification.Announcement(text).post()
        }
    ) {
        self.announce = announce
    }

    /// Nothing is left to do for this key. The one it had may still name the invite that led here,
    /// which is done with once the journal is open at the key's address.
    func isOpen(for key: OpenKey) -> Bool {
        if self.activeOpenKey == key { return true }
        guard let active = self.activeOpenKey, active.socialJoinRequestID != nil, key.socialJoinRequestID == nil,
              let openID = key.openID, active.openID == openID else { return false }
        return self.phase == .loadWeb(path: key.path)
    }

    static func needsInitialProbe(
        path: String,
        socialJoinRequest: PendingSocialJoinState.OpenRequest?,
        hasHeldInvite: Bool
    ) -> Bool {
        if socialJoinRequest != nil { return true }
        return path == "/" && hasHeldInvite
    }

    static func statusText(for notice: SocialJoinCardStatusNotice) -> String {
        switch notice {
        case .needsUpdate:
            AppStrings.ios_social_join_status_needsupdate()
        case .stillNeedsUpdate:
            AppStrings.ios_social_join_status_stillneedsupdate()
        case .notReady:
            AppStrings.ios_social_join_status_notready()
        case .stillNotReady:
            AppStrings.ios_social_join_status_stillnotready()
        case .unreachable:
            AppStrings.ios_social_join_status_unreachable()
        }
    }

    func beginOpen(
        key: OpenKey,
        path: String,
        socialJoinRequest: PendingSocialJoinState.OpenRequest?,
        state: PendingSocialJoinState?,
        isPaired: Bool,
        journalSendConfirmed: Bool,
        localPort: Int?,
        onResolvedWebNavigation: @escaping @MainActor () -> Void
    ) {
        self.cancelProbe()
        self.activeOpenKey = key

        if let request = socialJoinRequest {
            guard SocialJoinLink.isValidSpaceRef(request.spaceRef) else {
                self.phase = .loadWeb(path: "/")
                return
            }
            guard isPaired && journalSendConfirmed, let port = localPort else {
                self.phase = .waitingForConnection(mode: .explicitJoin, spaceRef: request.spaceRef)
                return
            }
            self.startInitialProbe(
                mode: .explicitJoin,
                spaceRef: request.spaceRef,
                port: port,
                state: state,
                onResolvedWebNavigation: onResolvedWebNavigation
            )
            return
        }

        if path == "/", let state, let heldRef = state.loadHeldSpaceRef() {
            guard isPaired && journalSendConfirmed, let port = localPort else {
                self.phase = .waitingForConnection(mode: .normalOpen, spaceRef: heldRef)
                return
            }
            self.startInitialProbe(
                mode: .normalOpen,
                spaceRef: heldRef,
                port: port,
                state: state,
                onResolvedWebNavigation: onResolvedWebNavigation
            )
            return
        }

        self.phase = .loadWeb(path: path)
    }

    func connectionOrConfirmationChanged(
        previousPort: Int?,
        isPaired: Bool,
        journalSendConfirmed: Bool,
        localPort: Int?,
        state: PendingSocialJoinState?,
        onResolvedWebNavigation: @escaping @MainActor () -> Void
    ) {
        guard isPaired && journalSendConfirmed, let port = localPort else { return }
        switch self.phase {
        case .waitingForConnection(let mode, let spaceRef):
            let effectiveRef: String
            if mode == .normalOpen {
                guard let latest = state?.loadHeldSpaceRef() else {
                    self.phase = .loadWeb(path: "/")
                    return
                }
                effectiveRef = latest
            } else {
                effectiveRef = spaceRef
            }
            self.startInitialProbe(
                mode: mode,
                spaceRef: effectiveRef,
                port: port,
                state: state,
                onResolvedWebNavigation: onResolvedWebNavigation
            )
        case .initialProbeUnreachable(let mode, let spaceRef):
            guard previousPort == nil else { return }
            self.startInitialProbe(
                mode: mode,
                spaceRef: spaceRef,
                port: port,
                state: state,
                onResolvedWebNavigation: onResolvedWebNavigation
            )
        case .loadWeb, .probingInitial, .heldCard:
            break
        }
    }

    func retryInitialUnreachable(
        localPort: Int?,
        state: PendingSocialJoinState?,
        onRetryTunnel: () -> Void,
        onResolvedWebNavigation: @escaping @MainActor () -> Void
    ) {
        guard case .initialProbeUnreachable(let mode, let spaceRef) = self.phase else { return }
        guard let port = localPort else {
            self.phase = .waitingForConnection(mode: mode, spaceRef: spaceRef)
            onRetryTunnel()
            return
        }
        self.startInitialProbe(
            mode: mode,
            spaceRef: spaceRef,
            port: port,
            state: state,
            onResolvedWebNavigation: onResolvedWebNavigation
        )
    }

    func tryAgainFromCard(
        localPort: Int?,
        state: PendingSocialJoinState?,
        onRetryTunnel: () -> Void,
        onResolvedWebNavigation: @escaping @MainActor () -> Void
    ) {
        guard case .heldCard(let kind, let spaceRef, isChecking: false, _) = self.phase else { return }
        self.cancelProbe()
        let generation = self.probeGeneration

        guard let port = localPort, let state else {
            self.phase = .heldCard(kind: kind, spaceRef: spaceRef, isChecking: false, notice: .unreachable)
            self.announce(Self.statusText(for: .unreachable))
            onRetryTunnel()
            return
        }

        self.phase = .heldCard(kind: kind, spaceRef: spaceRef, isChecking: true, notice: nil)
        self.probeTask = Task { @MainActor [weak self] in
            let status = await state.probeStatus(port)
            guard let self, !Task.isCancelled, self.probeGeneration == generation else { return }
            self.probeTask = nil
            self.applyCardProbeResult(
                status,
                previousKind: kind,
                spaceRef: spaceRef,
                state: state,
                onResolvedWebNavigation: onResolvedWebNavigation
            )
        }
    }

    func openJournalFromCard(onResolvedWebNavigation: @escaping @MainActor () -> Void) {
        guard case .heldCard = self.phase else { return }
        self.cancelProbe()
        self.phase = .loadWeb(path: "/")
        onResolvedWebNavigation()
    }

    func discardInviteFromCard(
        state: PendingSocialJoinState?,
        onResolvedWebNavigation: @escaping @MainActor () -> Void
    ) {
        guard case .heldCard(_, let spaceRef, _, _) = self.phase else { return }
        self.cancelProbe()
        _ = state?.clearIfMatching(spaceRef)
        self.phase = .loadWeb(path: "/")
        onResolvedWebNavigation()
    }

    func teardown() {
        self.cancelProbe()
        if case .heldCard(let kind, let spaceRef, isChecking: true, let notice) = self.phase {
            self.phase = .heldCard(kind: kind, spaceRef: spaceRef, isChecking: false, notice: notice)
        }
    }

    func waitForInFlightProbeForTesting() async {
        await self.probeTask?.value
    }

    private func startInitialProbe(
        mode: SocialJoinProbeMode,
        spaceRef: String,
        port: Int,
        state: PendingSocialJoinState?,
        onResolvedWebNavigation: @escaping @MainActor () -> Void
    ) {
        self.cancelProbe()
        let generation = self.probeGeneration
        guard let state else {
            self.phase = .loadWeb(path: "/")
            return
        }
        self.phase = .probingInitial(mode: mode, spaceRef: spaceRef)
        self.probeTask = Task { @MainActor [weak self] in
            let status = await state.probeStatus(port)
            guard let self, !Task.isCancelled, self.probeGeneration == generation else { return }
            self.probeTask = nil
            self.applyInitialProbeResult(
                status,
                mode: mode,
                spaceRef: spaceRef,
                state: state,
                onResolvedWebNavigation: onResolvedWebNavigation
            )
        }
    }

    private func applyInitialProbeResult(
        _ status: SocialJoinCapabilityStatus,
        mode: SocialJoinProbeMode,
        spaceRef: String,
        state: PendingSocialJoinState,
        onResolvedWebNavigation: @escaping @MainActor () -> Void
    ) {
        switch status {
        case .supported:
            guard let joinPath = SocialJoinLink.joinPath(for: spaceRef) else {
                self.phase = .loadWeb(path: "/")
                return
            }
            _ = state.clearIfMatching(spaceRef)
            self.phase = .loadWeb(path: joinPath)
            onResolvedWebNavigation()
        case .needsUpdate:
            switch mode {
            case .explicitJoin:
                self.phase = .heldCard(kind: .needsUpdate, spaceRef: spaceRef, isChecking: false, notice: nil)
            case .normalOpen:
                self.phase = .loadWeb(path: "/")
            }
        case .notReady:
            switch mode {
            case .explicitJoin:
                self.phase = .heldCard(kind: .notReady, spaceRef: spaceRef, isChecking: false, notice: nil)
            case .normalOpen:
                self.phase = .loadWeb(path: "/")
            }
        case .unreachable:
            self.phase = .initialProbeUnreachable(mode: mode, spaceRef: spaceRef)
        }
    }

    private func applyCardProbeResult(
        _ status: SocialJoinCapabilityStatus,
        previousKind: SocialJoinCardKind,
        spaceRef: String,
        state: PendingSocialJoinState,
        onResolvedWebNavigation: @escaping @MainActor () -> Void
    ) {
        switch status {
        case .supported:
            guard let joinPath = SocialJoinLink.joinPath(for: spaceRef) else {
                self.phase = .loadWeb(path: "/")
                return
            }
            _ = state.clearIfMatching(spaceRef)
            self.phase = .loadWeb(path: joinPath)
            onResolvedWebNavigation()
        case .needsUpdate:
            let notice: SocialJoinCardStatusNotice = previousKind == .needsUpdate ? .stillNeedsUpdate : .needsUpdate
            self.phase = .heldCard(kind: .needsUpdate, spaceRef: spaceRef, isChecking: false, notice: notice)
            self.announce(Self.statusText(for: notice))
        case .notReady:
            let notice: SocialJoinCardStatusNotice = previousKind == .notReady ? .stillNotReady : .notReady
            self.phase = .heldCard(kind: .notReady, spaceRef: spaceRef, isChecking: false, notice: notice)
            self.announce(Self.statusText(for: notice))
        case .unreachable:
            self.phase = .heldCard(kind: previousKind, spaceRef: spaceRef, isChecking: false, notice: .unreachable)
            self.announce(Self.statusText(for: .unreachable))
        }
    }

    private func cancelProbe() {
        self.probeGeneration &+= 1
        self.probeTask?.cancel()
        self.probeTask = nil
    }
}
