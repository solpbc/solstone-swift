// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneSPL
import SwiftUI
import os

nonisolated enum KeyedEnrollmentLabel {
    static let maxUTF8Bytes = 256
    static let fallback = "Solstone"

    static func sanitize(_ raw: String) -> String {
        let filtered = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            $0.properties.generalCategory != .control
        }))
        let trimmed = filtered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        var result = String.UnicodeScalarView()
        var byteCount = 0
        for scalar in trimmed.unicodeScalars {
            let length = scalar.utf8.count
            if byteCount + length > maxUTF8Bytes { break }
            result.append(scalar)
            byteCount += length
        }
        let bounded = String(result).trimmingCharacters(in: .whitespacesAndNewlines)
        return bounded.isEmpty ? fallback : bounded
    }
}

struct KeyedComparison {
    typealias Snapshot = KeyedPairingSlot.Snapshot
    let id = UUID()
    let expected: Snapshot
    let mark: JournalMark
    let details: String

    init(slot: KeyedPairingSlot, expected: Snapshot) async throws {
        let spec = try await KeyedConnection.runBlocking { try slot.comparison(expected) }
        try Task.checkCancellation()
        guard let mark = JournalMark.validate(JournalMark(spec)),
              !spec.icon1.name.isEmpty, !spec.icon2.name.isEmpty,
              !spec.icon1.color.name.isEmpty, !spec.icon2.color.name.isEmpty else {
            throw KeyedStorageError.unavailable
        }
        self.expected = expected
        self.mark = mark
        self.details = AppStrings.ios_pairing_approval_full(
            spec.icon1.color.name, spec.icon1.name, String(spec.icon1.rot),
            spec.icon2.color.name, spec.icon2.name, String(spec.icon2.rot),
            spec.words[0], spec.words[1]
        )
    }

    func answer(_ matches: Bool, presentation: UUID, slot: KeyedPairingSlot) async throws -> Snapshot {
        guard presentation == self.id else { throw KeyedStorageError.unavailable }
        try Task.checkCancellation()
        let expected = self.expected
        return try await KeyedConnection.runBlocking {
            try slot.change(expected, matches ? .approve : .mismatch)
        }
    }
}

extension KeyedPairingSlot {
    func retryTarget(_ expected: Snapshot) async throws -> Snapshot {
        try Task.checkCancellation()
        switch expected.phase {
        case .restored, .moving:
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            let successor = try await withTaskCancellationHandler {
                try await KeyedConnection.runBlocking {
                    try self.move(expected, cancelled: { cancelled.withLock { $0 } })
                }
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
            try Task.checkCancellation()
            guard successor.phase == .proving else { throw KeyedStorageError.unavailable }
            return successor
        case .approved, .confirmed, .proving:
            return expected
        default:
            throw KeyedStorageError.unavailable
        }
    }
}

struct KeyedPairFlow: View {
    private typealias Snapshot = KeyedPairingSlot.Snapshot
    private enum Screen {
        case checking, entry, compare(KeyedComparison)
        case pending(Snapshot), endedWithDiscard(Snapshot), revokedMove(Snapshot), accepted, mismatch, unknown, unreadable, ended

        var title: String {
            switch self {
            case .checking: AppStrings.ios_pairing_approval_checking()
            case .entry: AppStrings.ios_pairing_pairingtitle()
            case .compare: SourceVocabulary.journalMarkConfirmQuestion
            case .pending: AppStrings.ios_pairing_approval_pending()
            case .accepted: AppStrings.ios_pairing_approval_connected()
            case .mismatch: AppStrings.ios_pairing_approval_mismatch()
            case .unknown: AppStrings.ios_pairing_approval_unknown()
            case .unreadable: AppStrings.ios_pairing_approval_unreadable()
            case .revokedMove: AppStrings.ios_pairing_move_needsnewpairing()
            case .ended, .endedWithDiscard: AppStrings.ios_pairing_approval_ended()
            }
        }

        var subtitle: String {
            switch self {
            case .compare: AppStrings.ios_pairing_approval_compare()
            default: ""
            }
        }
    }

    @Environment(AppConfig.self) private var config
    @Environment(TunnelManager.self) private var tunnelManager
    @Environment(PairFlowPresence.self) private var presence
    @Environment(PairingHandoffState.self) private var handoff
    @State private var screen = Screen.checking
    @State private var discardTarget: Snapshot?
    @State private var work: Task<Void, Never>?
    @State private var admission: KeyedAdmission?
    let invitation: Data?
    let onBack: @MainActor () -> Void
    let onComplete: @MainActor () -> Void
    let onEntry: @MainActor () -> Void

    nonisolated static func invitation(from raw: String) -> Data? {
        let link = Self.normalizePastedLink(raw)
        return KeyedEnrollment.accepts(link) ? link : nil
    }

    nonisolated static func normalizePastedLink(_ raw: String) -> Data {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let components = URLComponents(string: trimmed),
           components.user == nil,
           components.password == nil,
           components.port == nil,
           let canonical = PairAliasNormalizer.canonicalURL(from: trimmed) {
            return Data(canonical.absoluteString.utf8)
        }
        return Data(trimmed.utf8)
    }

    var body: some View {
        OnboardingScaffold(title: self.screen.title, subtitle: self.screen.subtitle, alignment: .center) {
            switch self.screen {
            case .checking, .entry:
                ProgressView(self.screen.title)
            case .compare(let choice):
                JournalMarkView(identity: .mark(choice.mark))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(choice.details)
                Text(AppStrings.ios_pairing_approval_details())
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: choice.details)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("pairing.fullMark")
                ConfirmationWaiting()
                VStack {
                    Button { self.answer(false, choice.id) } label: {
                        Text(SourceVocabulary.journalMarkMismatchButton).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    Button { self.answer(true, choice.id) } label: {
                        Text(SourceVocabulary.journalMarkConfirmButton).frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .buttonStyle(BrandQuietButtonStyle())
                .id(choice.id)
                self.discardButton(choice.expected)
            case .pending(let snapshot):
                Button(AppStrings.ios_home_taprecoveryretry()) {
                    self.run { slot in
                        let target = try await slot.retryTarget(snapshot)
                        let isNew = snapshot.phase == .approved || snapshot.phase == .confirmed
                        return try await self.connect(slot, target, isNewPairing: isNew)
                    }
                }
                .buttonStyle(BrandQuietButtonStyle())
                .frame(minHeight: 44)
                self.discardButton(snapshot)
            case .endedWithDiscard(let snapshot), .revokedMove(let snapshot):
                self.discardButton(snapshot)
            case .unknown, .unreadable, .mismatch, .ended:
                Button(AppStrings.ios_home_taprecoveryretry()) { self.resume() }
                    .buttonStyle(BrandQuietButtonStyle())
                    .frame(minHeight: 44)
            case .accepted:
                EmptyView()
            }
            Button(AppStrings.ios_pairing_back()) {
                self.stop()
                self.onBack()
            }
            .frame(minWidth: 44, minHeight: 44)
        }
        .alert(AppStrings.ios_home_headingfocused(), isPresented: Binding(
            get: { self.discardTarget != nil },
            set: { if !$0 { self.discardTarget = nil } }
        ), presenting: self.discardTarget) { target in
            Button(AppStrings.ios_migration_picker_cancel(), role: .cancel) {}
            Button(AppStrings.ios_home_body12(), role: .destructive) { self.discard(target) }
        } message: { _ in
            Text(SourceVocabulary.waitingGoesToNextJournal)
        }
        .onAppear {
            self.presence.increment()
            self.handoff.pairingInProgress = true
            self.resume(invitation: self.invitation)
        }
        .onDisappear {
            self.handoff.pairingInProgress = false
            self.presence.decrement()
            self.stop()
        }
    }

    private func discardButton(_ snapshot: Snapshot) -> some View {
        Button(role: .destructive) { self.discardTarget = snapshot } label: {
            Text(SourceVocabulary.reinstallNoticeForget).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(BrandQuietButtonStyle())
    }

    private func stop() {
        self.work?.cancel()
        self.work = nil
        self.admission?.cancel()
        self.admission = nil
        self.handoff.stagedDraft = nil
        self.screen = .checking
    }

    private func discard(_ snapshot: Snapshot) {
        self.run { slot in
            _ = try await Self.discardSnapshot(
                snapshot,
                slot: slot,
                config: self.config,
                tunnelManager: self.tunnelManager
            )
            self.config.setPendingKeyedMark(false)
            return .entry
        }
    }

    static func discardSnapshot(
        _ snapshot: KeyedPairingSlot.Snapshot,
        slot: KeyedPairingSlot,
        config: AppConfig,
        tunnelManager: TunnelManager
    ) async throws -> KeyedPairingSlot.Snapshot {
        if let handle = snapshot.binding?.handle,
           config.store.snapshot().pairing?.keyed?.handle == handle {
            let ok = await ownerUnpair(appConfig: config, tunnelManager: tunnelManager)
            guard ok else { throw KeyedStorageError.unavailable }
            return try await KeyedConnection.runBlocking { try slot.current() }
        }
        return try await KeyedConnection.runBlocking {
            try slot.change(snapshot, .remove)
        }
    }

    private func requireEmptyLegacy() async throws {
        try await Self.verifyEmptyLegacy(store: self.config.store)
    }

    static func verifyEmptyLegacy(store: PairingCredentialStore) async throws {
        let old = store.snapshot()
        guard old.pairing?.isKeyed != false,
              old.failedDurableClear == nil,
              !store.hasPendingKeyedInvalidation else {
            throw KeyedStorageError.unavailable
        }
        let empty = try await KeyedConnection.runBlocking { try store.reloadLegacyPairingOnly() == nil }
        guard empty else { throw KeyedStorageError.unavailable }
    }

    private func run(_ action: @escaping @MainActor (KeyedPairingSlot) async throws -> Screen) {
        guard self.work == nil else { return }
        self.screen = .checking
        self.work = Task { @MainActor in
            self.config.beginKeyedPairingWork()
            defer { self.config.endKeyedPairingWork() }
            let result: Screen
            do {
                try Task.checkCancellation()
                try await self.requireEmptyLegacy()
                let slot: KeyedPairingSlot
                if let shared = self.config.store.keyedSlot {
                    slot = shared
                } else {
                    slot = try await KeyedConnection.runBlocking { KeyedPairingSlot(items: try PrivateKeyedItems()) }
                }
                result = try await action(slot)
            } catch let refusal as KeyedPairingSlot.RevokedMove {
                result = .revokedMove(refusal.target)
            } catch {
                result = .unknown
            }
            guard !Task.isCancelled else { return }
            self.work = nil
            self.screen = result
            if case .entry = result { self.onEntry() }
            switch result {
            case .entry, .accepted, .checking: break
            default: UIAccessibility.post(notification: .screenChanged, argument: result.title)
            }
        }
    }

    private func resume(invitation: Data? = nil) {
        self.run { slot in
            let snapshot = try await KeyedConnection.runBlocking { try slot.current() }
            switch snapshot.phase {
            case .vacant:
                guard let invitation else { return .entry }
                let label = KeyedEnrollmentLabel.sanitize(PairFlowCoordinator.deviceLabel())
                let cancelled = OSAllocatedUnfairLock(initialState: false)
                let staged = try await withTaskCancellationHandler {
                    try await KeyedConnection.runBlocking {
                        try slot.enroll(link: invitation, label: label, replacing: snapshot,
                                        cancelled: { cancelled.withLock { $0 } })
                    }
                } onCancel: {
                    cancelled.withLock { $0 = true }
                }
                try Task.checkCancellation()
                return await self.present(slot, staged)
            case .unconfirmed: return await self.present(slot, snapshot)
            case .approved, .confirmed, .restored, .moving, .proving: return .pending(snapshot)
            case .incomplete, .needsRoute, .recovery: return .endedWithDiscard(snapshot)
            default: return .unknown
            }
        }
    }

    private func present(_ slot: KeyedPairingSlot, _ snapshot: Snapshot) async -> Screen {
        self.config.setPendingKeyedMark(true)
        do { return .compare(try await KeyedComparison(slot: slot, expected: snapshot)) }
        catch { return .unreadable }
    }

    private func answer(_ matches: Bool, _ id: UUID) {
        guard case .compare(let choice) = self.screen, choice.id == id else { return }
        self.run { slot in
            let next = try await choice.answer(matches, presentation: id, slot: slot)
            self.config.setPendingKeyedMark(false)
            guard matches else { return .mismatch }
            if let jid = next.binding?.jid {
                self.config.saveJournalMark(choice.mark, journalID: jid)
            }
            return try await self.connect(slot, next, mark: choice.mark, isNewPairing: true)
        }
    }

    private func connect(
        _ slot: KeyedPairingSlot,
        _ expected: Snapshot,
        mark: JournalMark? = nil,
        isNewPairing: Bool
    ) async throws -> Screen {
        try Task.checkCancellation()
        try await self.requireEmptyLegacy()
        let guardState = try await KeyedConnection.runBlocking { try KeyedAdmission(slot: slot, expected: expected) }
        if Task.isCancelled {
            guardState.cancel()
            throw CancellationError()
        }
        self.admission = guardState
        defer {
            if self.admission === guardState { self.admission = nil }
        }
        do {
            let live = try await KeyedConnection.open(guardState)
            let closed = await live.close()
            try Task.checkCancellation()
            let (removed, accepted, confirmed) = try await KeyedConnection.runBlocking {
                (guardState.removed(), guardState.completedCheck(closed: closed), guardState.confirmed())
            }
            if removed { return .ended }
            guard accepted, let confirmed else { return .unknown }
            try self.config.adoptKeyedPairing(confirmed, mark: mark, isNewPairing: isNewPairing)
            self.onComplete()
            return .accepted
        } catch {
            let removed = (try? await KeyedConnection.runBlocking { guardState.removed() }) == true
            return removed ? .ended : .unknown
        }
    }
}
