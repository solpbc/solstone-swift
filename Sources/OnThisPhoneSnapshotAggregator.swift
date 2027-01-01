// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// Where the item of a page still open on it has got to.
nonisolated enum OnThisPhoneStanding: Equatable, Sendable {
    case here(OnThisPhoneItem)
    case inJournal
    /// It isn't here any more, and nothing says the journal has it.
    case gone
}

@MainActor
enum OnThisPhoneSnapshotAggregator {
    static func snapshot(
        share: ShareTransferHolder,
        mobileSegmentUploader: MobileSegmentUploader,
        transferEngine: TransferEngine
    ) async -> OnThisPhoneAggregateSnapshot {
        let mobileSnapshots = await transferEngine.itemSnapshots(sourceKey: ObserverAudioTransferSource.mobileSegment)
        let watchSnapshots = await transferEngine.itemSnapshots(sourceKey: ObserverAudioTransferSource.watch)
        let calendarSnapshots = await transferEngine.itemSnapshots(sourceKey: CalendarTransfer.sourceKey)
        let obsidianSnapshots = await transferEngine.itemSnapshots(sourceKey: ObsidianTransfer.sourceKey)
        let mobileResults = await ObserverAudioTransferSnapshotMapper.mobileSegmentSourceResults(
            snapshots: mobileSnapshots,
            engine: transferEngine
        )
        let watchResult = await ObserverAudioTransferSnapshotMapper.sourceResult(
            snapshots: watchSnapshots,
            source: .watch,
            engine: transferEngine
        )
        // Share includes delivered ledger entries; observation rows combine engine items with local finalize failures.
        return self.snapshot(sources: [
            OnThisPhoneSourceSnapshot(
                sourceKind: .audio,
                result: self.combinedResult(
                    mobileSegmentUploader.onThisPhoneSnapshot(for: .audio),
                    mobileResults[.audio] ?? .loaded(items: []),
                    watchResult
                )
            ),
            OnThisPhoneSourceSnapshot(
                sourceKind: .location,
                result: self.combinedResult(
                    mobileSegmentUploader.onThisPhoneSnapshot(for: .location),
                    mobileResults[.location] ?? .loaded(items: [])
                )
            ),
            OnThisPhoneSourceSnapshot(
                sourceKind: .screencast,
                result: self.combinedResult(
                    mobileSegmentUploader.onThisPhoneSnapshot(for: .screencast),
                    mobileResults[.screencast] ?? .loaded(items: [])
                )
            ),
            OnThisPhoneSourceSnapshot(sourceKind: .share, result: await share.onThisPhoneSourceSnapshot()),
            OnThisPhoneSourceSnapshot(
                sourceKind: .calendar,
                result: .loaded(items: OnThisPhoneItemSort.newestFirst(CalendarTransferHolder.items(snapshots: calendarSnapshots)))
            ),
            OnThisPhoneSourceSnapshot(
                sourceKind: .obsidian,
                result: .loaded(items: OnThisPhoneItemSort.newestFirst(ObsidianTransferHolder.items(snapshots: obsidianSnapshots)))
            ),
        ])
    }

    static func standing(
        of item: OnThisPhoneItem,
        share: ShareTransferHolder,
        mobileSegmentUploader: MobileSegmentUploader,
        transferEngine: TransferEngine
    ) async throws -> OnThisPhoneStanding {
        let rows = try await self.rows(
            of: item, share: share, mobileSegmentUploader: mobileSegmentUploader, transferEngine: transferEngine
        )
        if let row = rows.first(where: { $0.sourceKind == item.sourceKind }) { return .here(row) }
        switch OnThisPhoneItemID(sourceKind: item.sourceKind, id: item.id) {
        case nil, .mobileSegment:
            // A stretch can leave its folder without a part that couldn't be read, so the journal having the
            // stretch doesn't mean it has this part.
            return .gone
        case .share(let itemID), .transfer(let itemID, _), .mobileSegmentTransfer(let itemID, _),
             .calendarTransfer(let itemID), .obsidianTransfer(let itemID):
            return await transferEngine.isInJournal(itemID: itemID) ? .inJournal : .gone
        }
    }

    /// The rows of what `item` is a row of, as it stands now. Empty once nothing of it is here to send. Throws when
    /// that can't be read.
    static func rows(
        of item: OnThisPhoneItem,
        share: ShareTransferHolder,
        mobileSegmentUploader: MobileSegmentUploader,
        transferEngine: TransferEngine
    ) async throws -> [OnThisPhoneItem] {
        guard let id = OnThisPhoneItemID(sourceKind: item.sourceKind, id: item.id) else { return [] }
        switch id {
        case .share(let itemID):
            guard case .loaded(let items) = await share.onThisPhoneSourceSnapshot() else {
                throw CocoaError(.fileReadUnknown)
            }
            return items.filter { $0.dropID == itemID }
        case .transfer(let itemID, let source):
            let snapshots = await transferEngine.itemSnapshot(itemID: itemID).map { [$0] } ?? []
            return await ObserverAudioTransferSnapshotMapper.items(snapshots: snapshots, source: source, engine: transferEngine)
        case .mobileSegment(let segmentID, _), .mobileSegmentTransfer(let segmentID, _):
            // A stretch moves from its own folder into the queue and keeps its ID, so the folder is read first: one
            // that moves in between is still found.
            let inFolder = Result { try mobileSegmentUploader.onThisPhoneItems(segmentID: segmentID) }
            if let snapshot = await transferEngine.itemSnapshot(itemID: segmentID) {
                return await ObserverAudioTransferSnapshotMapper.mobileSegmentItems(snapshots: [snapshot], engine: transferEngine)
            }
            return try inFolder.get()
        case .calendarTransfer(let itemID):
            return CalendarTransferHolder.items(snapshots: await transferEngine.itemSnapshot(itemID: itemID).map { [$0] } ?? [])
        case .obsidianTransfer(let itemID):
            return ObsidianTransferHolder.items(snapshots: await transferEngine.itemSnapshot(itemID: itemID).map { [$0] } ?? [])
        }
    }

    static func snapshot(sources: [OnThisPhoneSourceSnapshot]) -> OnThisPhoneAggregateSnapshot {
        let interval = DrainSignpost.begin(.aggregatePublication, source: .aggregate)
        let items = sources.flatMap { source in
            source.result.items
        }
        let snapshot = OnThisPhoneAggregateSnapshot(
            sources: sources,
            items: OnThisPhoneItemSort.newestFirst(items)
        )
        DrainSignpost.end(
            interval,
            source: .aggregate,
            fields: DrainFields(
                status: "success",
                items: snapshot.items.count,
                sources: sources.count,
                failedSources: snapshot.failedSourceCount
            )
        )
        return snapshot
    }

    static func combinedResult(
        _ results: OnThisPhoneSourceResult...
    ) -> OnThisPhoneSourceResult {
        if results.allSatisfy({ result in
            if case .failed = result { return true }
            return false
        }) {
            return .failed
        }
        var items: [OnThisPhoneItem] = []
        for result in results {
            items.append(contentsOf: result.items)
        }
        return .loaded(items: OnThisPhoneItemSort.newestFirst(items))
    }
}
