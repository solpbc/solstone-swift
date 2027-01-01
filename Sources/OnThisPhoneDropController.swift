// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation

/// The owner's drops, from the tap to the last moment they can be undone and until they are done. It lives as
/// long as the app, so leaving the page doesn't end a drop.
@MainActor
@Observable
final class OnThisPhoneDropController {
    struct Entry: Identifiable {
        let id: UUID
        let descriptor: String
        fileprivate let window: Task<Void, any Error>
        fileprivate var isCommitting = false
    }

    /// A drop that didn't end as asked.
    struct Notice: Identifiable, Equatable {
        let id: UUID
        let outcome: OwnerDropOutcome
        let descriptor: String

        var text: String {
            switch self.outcome {
            case .alreadyInJournal: AppStrings.ios_app_onthisphonedropalreadyinjournal(self.descriptor)
            case .waitingAgain: AppStrings.ios_app_onthisphonedropwaiting(self.descriptor)
            case .failed, .removed: AppStrings.ios_app_onthisphonedropfailed(self.descriptor)
            }
        }
    }

    @ObservationIgnored private var entries: [Entry] = []
    /// The last thing under way for an item, its undo included.
    @ObservationIgnored private var work: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var removedIDs: Set<UUID> = []
    @ObservationIgnored private let window: Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// The drops whose rows stay hidden: under way, or done in this run.
    private(set) var hiddenIDs: Set<UUID> = []
    /// The newest drop that can still be undone.
    private(set) var surfaced: Entry?
    /// Each waits until the page has shown it, since a drop can end while the owner is elsewhere.
    private var notices: [Notice] = []
    var notice: Notice? { self.notices.first }

    init(
        window: Duration = .seconds(5),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.window = window
        self.sleep = sleep
    }

    /// A drop the owner confirmed on `item`. It goes by how the item stands now, which can be newer than its row.
    func requestDrop(
        of item: OnThisPhoneItem,
        descriptor: String,
        share: ShareTransferHolder,
        transferEngine: TransferEngine,
        mobileSegmentUploader: MobileSegmentUploader,
        removeWatchStaging: (@MainActor @Sendable (UUID) -> Void)? = nil
    ) {
        guard let dropID = item.dropID, let commit = makeDropCommit(
            for: item,
            share: share,
            transferEngine: transferEngine,
            mobileSegmentUploader: mobileSegmentUploader,
            removeWatchStaging: removeWatchStaging
        ) else {
            return
        }
        self.requestDrop(
            id: dropID,
            descriptor: descriptor,
            hold: { await transferEngine.holdForDrop(itemID: dropID) },
            release: { await transferEngine.releaseDrop(itemID: dropID) },
            refusal: {
                guard let rows = try? await OnThisPhoneSnapshotAggregator.rows(
                    of: item, share: share, mobileSegmentUploader: mobileSegmentUploader, transferEngine: transferEngine
                ) else {
                    return .failed
                }
                // With no rows left there is nothing waiting, and `commit` says what became of it.
                return rows.allSatisfy(\.canDrop) ? nil : .waitingAgain
            },
            commit: commit
        )
    }

    /// `hold` keeps the item from being sent while it can be undone, and `release` lets it go on after an undo.
    /// The two and `commit` run in order for one item, so an undo can't overtake the request it takes back.
    /// `refusal` is asked once the item is held. What stopped can have started waiting again while the owner was being
    /// asked, and then nothing is dropped and the notice says why.
    func requestDrop(
        id: UUID,
        descriptor: String,
        hold: @escaping @MainActor () async -> Void = {},
        release: @escaping @MainActor () async -> Void = {},
        refusal: @escaping @MainActor () async -> OwnerDropOutcome? = { nil },
        commit: @escaping @MainActor () async -> OwnerDropOutcome
    ) {
        guard !self.entries.contains(where: { $0.id == id }) else { return }
        let duration = self.window, sleep = self.sleep
        let window = Task { try await sleep(duration) }
        self.entries.append(Entry(id: id, descriptor: descriptor, window: window))
        self.refreshDerivedState()
        let earlier = self.work[id]
        self.work[id] = Task {
            await earlier?.value
            await hold()
            if let refusal = await refusal() {
                await release()
                self.turnDown(id, of: window, outcome: refusal)
                return
            }
            guard case .success = await window.result, self.beginCommit(id, of: window) else {
                await release()
                return
            }
            self.finish(id, descriptor: descriptor, outcome: await commit())
        }
    }

    func undo(id: UUID) {
        guard let index = self.entries.firstIndex(where: { $0.id == id && !$0.isCommitting }) else { return }
        self.entries.remove(at: index).window.cancel()
        self.refreshDerivedState()
    }

    /// The page is showing this one, so its time runs. A page that goes away before then shows it again later.
    func noticeShown(_ id: UUID) async {
        do { try await self.sleep(self.window) } catch { return }
        self.notices.removeAll { $0.id == id }
    }
}

private extension OnThisPhoneDropController {
    /// `false` when the owner undid this drop, also in the moment its window ended.
    func beginCommit(_ id: UUID, of window: Task<Void, any Error>) -> Bool {
        guard let index = self.entries.firstIndex(where: { $0.id == id && $0.window == window }) else { return false }
        self.entries[index].isCommitting = true
        self.refreshDerivedState()
        return true
    }

    /// Nothing to say when the owner has already undone it.
    func turnDown(_ id: UUID, of window: Task<Void, any Error>, outcome: OwnerDropOutcome) {
        guard let index = self.entries.firstIndex(where: { $0.id == id && $0.window == window }) else { return }
        let entry = self.entries.remove(at: index)
        entry.window.cancel()
        self.refreshDerivedState()
        self.notices.append(Notice(id: UUID(), outcome: outcome, descriptor: entry.descriptor))
    }

    func finish(_ id: UUID, descriptor: String, outcome: OwnerDropOutcome) {
        self.entries.removeAll { $0.id == id }
        if outcome == .failed {
            self.removedIDs.remove(id)
        } else {
            self.removedIDs.insert(id)
        }
        self.refreshDerivedState()
        guard outcome != .removed else { return }
        self.notices.append(Notice(id: UUID(), outcome: outcome, descriptor: descriptor))
    }

    func refreshDerivedState() {
        self.hiddenIDs = self.removedIDs.union(self.entries.map(\.id))
        self.surfaced = self.entries.last { !$0.isCommitting }
    }
}

/// What ends a drop of `item` once it can't be undone any more. Nil for an item that can't be dropped.
@MainActor
func makeDropCommit(
    for item: OnThisPhoneItem,
    share: ShareTransferHolder,
    transferEngine: TransferEngine,
    mobileSegmentUploader: MobileSegmentUploader,
    removeWatchStaging: (@MainActor @Sendable (UUID) -> Void)? = nil
) -> (@MainActor () async -> OwnerDropOutcome)? {
    guard let itemID = OnThisPhoneItemID(sourceKind: item.sourceKind, id: item.id), let dropID = itemID.dropID else {
        return nil
    }
    let wasInJournal = item.sendState == .inYourJournal
    return {
        let outcome: OwnerDropOutcome
        switch itemID {
        case .share:
            outcome = await share.commitDrop(itemID: dropID)
        case .mobileSegment, .mobileSegmentTransfer:
            // A stretch can have moved from its own folder into the queue since the owner asked.
            outcome = await transferEngine.commitDrop(itemID: dropID)
            if outcome != .failed { mobileSegmentUploader.dropSegment(segmentID: dropID) }
        case .transfer(_, let source):
            let segmentID = await transferEngine.itemSnapshot(itemID: dropID)?.manifest.observerIngest?.sessionID
            outcome = await transferEngine.commitDrop(itemID: dropID)
            // What the journal took is cleared as delivered, not as dropped.
            if outcome == .removed, source == .watch, let segmentID { removeWatchStaging?(segmentID) }
        case .calendarTransfer, .obsidianTransfer:
            return .failed
        }
        // The row already said it was in the journal, so that is no news.
        return outcome == .alreadyInJournal && wasInJournal ? .removed : outcome
    }
}

/// The owner's "try now" on one item. The commit answers whether the item was sent back to the
/// queue: `false` means it is still held (its cached body could not be dropped, say), and the
/// item's page says so rather than leaving the tap unanswered.
@MainActor
func makeRetryCommit(
    for item: OnThisPhoneItem,
    share: ShareTransferHolder,
    transferEngine: TransferEngine,
    mobileSegmentUploader: MobileSegmentUploader
) -> (@MainActor () async -> Bool)? {
    guard let itemID = OnThisPhoneItemID(sourceKind: item.sourceKind, id: item.id) else {
        return nil
    }

    switch itemID {
    case .share(let id):
        return { await share.retryShare(itemID: id) }
    case .mobileSegment(let segmentID, _):
        return {
            await mobileSegmentUploader.resolveFinalizeFailurePile()
            return !mobileSegmentUploader.isFinalizeFailureHeld(segmentID: segmentID)
        }
    case .mobileSegmentTransfer(let itemID, _):
        return {
            (try? await transferEngine.retryAttention(itemID: itemID)) ?? false
        }
    case .transfer(let itemID, _), .calendarTransfer(let itemID), .obsidianTransfer(let itemID):
        return {
            (try? await transferEngine.retryAttention(itemID: itemID)) ?? false
        }
    }
}
