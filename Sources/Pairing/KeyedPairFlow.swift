// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#if DEBUG && SOLSTONE_SPL2
import SolstoneSPL
import SwiftUI

struct KeyedComparison {
    typealias Snapshot = KeyedPairingSlot.Snapshot
    let id = UUID()
    let expected: Snapshot
    let mark: JournalMark
    let details: String

    init(slot: KeyedPairingSlot, expected: Snapshot) async throws {
        let spec = try await Task.detached { try slot.comparison(expected) }.value
        guard let mark = JournalMark.validate(JournalMark(spec)),
              !spec.icon1.name.isEmpty, !spec.icon2.name.isEmpty,
              !spec.icon1.color.name.isEmpty, !spec.icon2.color.name.isEmpty,
              try slot.current() == expected else { throw KeyedStorageError.unavailable }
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
        let fresh = try await Self(slot: slot, expected: self.expected)
        try Task.checkCancellation()
        guard fresh.mark == self.mark else { throw KeyedStorageError.unavailable }
        return try slot.change(self.expected, matches ? .approve : .mismatch)
    }
}

extension KeyedPairingSlot {
    func retryTarget(_ expected: Snapshot) async throws -> Snapshot {
        try Task.checkCancellation()
        switch expected.phase {
        case .restored, .moving:
            let attempt = Task.detached {
                try self.move(expected, cancelled: { Task.isCancelled })
            }
            let successor = try await withTaskCancellationHandler {
                try await attempt.value
            } onCancel: {
                attempt.cancel()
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
        case checking, entry(Snapshot), invalid(Snapshot), compare(KeyedComparison)
        case pending(Snapshot), accepted, mismatch, unknown, unreadable, ended

        var title: String {
            switch self {
            case .checking: AppStrings.ios_pairing_approval_checking()
            case .entry, .invalid: AppStrings.ios_pairing_pairingtitle()
            case .compare: SourceVocabulary.journalMarkConfirmQuestion
            case .pending: AppStrings.ios_pairing_approval_pending()
            case .accepted: AppStrings.ios_pairing_approval_connected()
            case .mismatch: AppStrings.ios_pairing_approval_mismatch()
            case .unknown: AppStrings.ios_pairing_approval_unknown()
            case .unreadable: AppStrings.ios_pairing_approval_unreadable()
            case .ended: AppStrings.ios_pairing_approval_ended()
            }
        }

        var subtitle: String {
            switch self {
            case .compare: AppStrings.ios_pairing_approval_compare()
            case .invalid: AppStrings.ios_pairing_approval_invalid()
            default: ""
            }
        }
    }

    @Environment(AppConfig.self) private var config
    @Environment(PairFlowPresence.self) private var presence
    @Environment(PairingHandoffState.self) private var handoff
    @State private var screen = Screen.checking
    @State private var draft = ""
    @State private var work: Task<Void, Never>?
    @State private var admission: KeyedAdmission?
    let onBack: @MainActor () -> Void

    var body: some View {
        OnboardingScaffold(title: self.screen.title, subtitle: self.screen.subtitle, alignment: .center) {
            switch self.screen {
            case .checking:
                ProgressView()
            case .entry(let snapshot), .invalid(let snapshot):
                SecureField(AppStrings.ios_pairing_pairingtitle(), text: self.$draft)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("pairing.link")
                Button(AppStrings.ios_app_journallivesconnectaction()) { self.submit(snapshot) }
                    .buttonStyle(BrandProminentButtonStyle())
                    .disabled(self.draft.isEmpty)
            case .compare(let choice):
                JournalMarkView(identity: .mark(choice.mark))
                    .accessibilityHidden(true)
                Text(AppStrings.ios_pairing_approval_details()).font(.headline)
                Text(verbatim: choice.details)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("pairing.fullMark")
                VStack {
                    Button(SourceVocabulary.journalMarkMismatchButton) { self.answer(false, choice.id) }
                    Button(SourceVocabulary.journalMarkConfirmButton) { self.answer(true, choice.id) }
                }
                .buttonStyle(BrandQuietButtonStyle())
                .id(choice.id)
            case .pending(let snapshot):
                Button(AppStrings.ios_home_taprecoveryretry()) {
                    self.run { slot in
                        let target = try await slot.retryTarget(snapshot)
                        return try await self.connect(slot, target)
                    }
                }
                .buttonStyle(BrandQuietButtonStyle())
            case .unknown, .unreadable, .mismatch, .ended:
                Button(AppStrings.ios_home_taprecoveryretry()) { self.resume() }
                    .buttonStyle(BrandQuietButtonStyle())
            case .accepted:
                EmptyView()
            }
            Button(AppStrings.ios_pairing_back()) {
                self.stop()
                self.onBack()
            }
        }
        .onAppear {
            self.presence.increment()
            self.resume()
        }
        .onChange(of: self.handoff.stagedDraft) { _, _ in self.takeDraft() }
        .onDisappear {
            self.presence.decrement()
            self.stop()
        }
    }

    private func takeDraft() {
        guard let incoming = self.handoff.stagedDraft else { return }
        self.handoff.stagedDraft = nil
        switch self.screen {
        case .entry, .invalid: self.draft = incoming
        default: break
        }
    }

    private func stop() {
        self.work?.cancel()
        self.work = nil
        self.admission?.cancel()
        self.admission = nil
        self.draft = ""
        self.handoff.stagedDraft = nil
        self.screen = .checking
    }

    private func requireEmptyLegacy() throws {
        let old = self.config.store.snapshot()
        guard self.config.confirmationStore.hasSettledSuccessfully, !self.config.isPaired,
              old.pairing == nil, old.failedDurableClear == nil,
              try self.config.store.reloadPairingFromKeychain() == nil else {
            throw KeyedStorageError.unavailable
        }
    }

    private func run(_ action: @escaping @MainActor (KeyedPairingSlot) async throws -> Screen) {
        guard self.work == nil else { return }
        self.screen = .checking
        self.work = Task { @MainActor in
            let result: Screen
            do {
                try Task.checkCancellation()
                try self.requireEmptyLegacy()
                result = try await action(KeyedPairingSlot(items: PrivateKeyedItems()))
            } catch {
                result = .unknown
            }
            guard !Task.isCancelled else { return }
            self.work = nil
            self.screen = result
            self.takeDraft()
        }
    }

    private func resume() {
        self.run { slot in
            let snapshot = try slot.current()
            switch snapshot.phase {
            case .vacant: return .entry(snapshot)
            case .unconfirmed: return await self.present(slot, snapshot)
            case .approved, .confirmed, .restored, .moving, .proving: return .pending(snapshot)
            default: return .unknown
            }
        }
    }

    private func present(_ slot: KeyedPairingSlot, _ snapshot: Snapshot) async -> Screen {
        do { return .compare(try await KeyedComparison(slot: slot, expected: snapshot)) }
        catch { return .unreadable }
    }

    private func submit(_ snapshot: Snapshot) {
        let bytes = Data(self.draft.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        self.draft = ""
        self.run { slot in
            guard KeyedEnrollment.accepts(bytes) else { return .invalid(snapshot) }
            let label = PairFlowCoordinator.deviceLabel()
            let issue = Task.detached {
                try slot.enroll(link: bytes, label: label, replacing: snapshot, cancelled: { Task.isCancelled })
            }
            let staged = try await withTaskCancellationHandler {
                try await issue.value
            } onCancel: {
                issue.cancel()
            }
            try Task.checkCancellation()
            return await self.present(slot, staged)
        }
    }

    private func answer(_ matches: Bool, _ id: UUID) {
        guard case .compare(let choice) = self.screen, choice.id == id else { return }
        self.run { slot in
            let next = try await choice.answer(matches, presentation: id, slot: slot)
            guard matches else { return .mismatch }
            return try await self.connect(slot, next)
        }
    }

    private func connect(_ slot: KeyedPairingSlot, _ expected: Snapshot) async throws -> Screen {
        try Task.checkCancellation()
        try self.requireEmptyLegacy()
        let guardState = try KeyedAdmission(slot: slot, expected: expected)
        self.admission = guardState
        do {
            let live = try await KeyedConnection.open(guardState)
            let closed = await live.close()
            try Task.checkCancellation()
            if guardState.removed() { return .ended }
            return guardState.completedCheck(closed: closed) ? .accepted : .unknown
        } catch {
            return guardState.removed() ? .ended : .unknown
        }
    }
}
#endif
