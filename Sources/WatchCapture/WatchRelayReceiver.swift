// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os

private let watchRelayReceiverLog = Logger(subsystem: "app.solstone.swift", category: "watch-relay")

@MainActor
@Observable
final class WatchRelayReceiver {
    static let rootDirectoryName = ["watch", "relay"].map(\.capitalized).joined()
    static let stagingDirectoryName = "staging"
    static let incomingDirectoryName = ".incoming"

    let stagingRootURL: URL
    private(set) var lastReceivedAt: Date?
    private(set) var lastStagingError: String?
    @ObservationIgnored
    var onSegmentStaged: ((UUID) -> Void)?

    private let session: any WatchConnectivitySession
    private let ledger: WatchSegmentLedger
    /// Nil in tests and when the app group is unavailable. A skipped count does not fail the receive.
    var intake: SourceIntakeStore? = nil
    private let fileWriter: any WatchFileWriting
    private let facts: WatchSourceFacts
    private let ageGate: AgeSignalGate

    init(
        session: any WatchConnectivitySession,
        ledger: WatchSegmentLedger,
        stagingRootURL: URL? = nil,
        fileWriter: any WatchFileWriting = FoundationWatchFileWriter(),
        fileManager: FileManager = .default,
        facts: WatchSourceFacts,
        ageGate: AgeSignalGate = .live
    ) throws {
        self.ageGate = ageGate
        self.session = session
        self.ledger = ledger
        self.fileWriter = fileWriter
        self.facts = facts
        self.stagingRootURL = try stagingRootURL
            ?? AppGroupContainer.rootURL(fileManager: fileManager)
                .appendingPathComponent(Self.rootDirectoryName, isDirectory: true)
                .appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
        let previous = self.session.onReceiveUserInfo
        self.session.onReceiveUserInfo = { [weak self] info in
            if let query = WatchRelayReceipts.decode(info, type: WatchRelayReceipts.query) {
                self?.answerReceiptQuery(query)
            } else {
                previous?(info)
            }
        }
        self.session.onReceiveFile = { [weak self] url, metadata in
            Task { @MainActor in
                await self?.receiveFile(url, metadata: metadata)
            }
        }
    }

    private func answerReceiptQuery(_ query: WatchRelayReceipts) {
        guard self.ageGate.allowsActivity(),
              !self.session.outstandingUserInfoTransferSnapshots.contains(where: { $0.recognizedType == .receiptReply }),
              let confirmed = self.ledger.confirmedIDs(in: query.ids) else { return }
        let reply = WatchRelayReceipts(
            token: query.token,
            ids: query.ids.filter { confirmed.contains($0) },
            unknown: query.ids.filter { !confirmed.contains($0) },
            deliveries: query.deliveries
        )
        if let info = reply.userInfo() { self.session.transferUserInfo(info) }
    }

    func receiveFile(_ scratchURL: URL, metadata: [String: Any]) async {
        // Non-audio transfers (typed by `kind`, such as Watch Glow) belong to their own receivers.
        guard metadata[WatchGlowRelayKind.metadataKey] == nil else {
            return
        }
        // Stopped or held by the launch check: the phone keeps nothing and acknowledges nothing,
        // so the recording stays with the watch.
        guard self.ageGate.allowsActivity() else {
            try? await self.fileWriter.removeItem(at: scratchURL)
            return
        }
        guard let idString = metadata["id"] as? String,
              let id = UUID(uuidString: idString)
        else {
            watchRelayReceiverLog.error("watch relay payload missing id")
            try? await self.fileWriter.removeItem(at: scratchURL)
            return
        }

        if self.ledger.isTerminal(id: id) {
            watchRelayReceiverLog.info("watch relay terminal duplicate id=\(id.uuidString, privacy: .public)")
            self.lastReceivedAt = Date()
            self.facts.noteSegmentFileReceived()
            self.sendACK(id: id)
            try? await self.fileWriter.removeItem(at: scratchURL)
            return
        }

        let committedURL = self.committedURL(for: id)
        if await self.fileWriter.fileExists(at: committedURL) {
            watchRelayReceiverLog.info("watch relay duplicate staged id=\(id.uuidString, privacy: .public)")
            self.lastReceivedAt = Date()
            self.facts.noteSegmentFileReceived()
            self.sendACK(id: id)
            self.onSegmentStaged?(id)
            try? await self.fileWriter.removeItem(at: scratchURL)
            return
        }

        let incomingURL = self.incomingURL(for: id)
        do {
            try await self.fileWriter.removeItem(at: incomingURL)
            try await WatchSegmentBundleCodec.decode(
                bundleURL: scratchURL,
                expectedID: id,
                destinationDirectory: incomingURL,
                fileWriter: self.fileWriter
            )
            try await self.fileWriter.moveItem(at: incomingURL, to: committedURL)
            self.ledger.recordReceived(id: id)
            self.noteWatchIntake(id: id, directory: committedURL)
            self.lastReceivedAt = Date()
            self.facts.noteSegmentFileReceived()
            self.lastStagingError = nil
            self.sendACK(id: id)
            self.onSegmentStaged?(id)
            watchRelayReceiverLog.info("watch relay staged id=\(id.uuidString, privacy: .public)")
        } catch {
            try? await self.fileWriter.removeItem(at: incomingURL)
            self.lastStagingError = String(describing: error)
            watchRelayReceiverLog.error("watch relay staging failed id=\(id.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        try? await self.fileWriter.removeItem(at: scratchURL)
    }

    /// Acknowledgements are queued by the system and survive a relaunch, so the replay covers
    /// only what a process death could have cut off: the last day. A recording the watch still
    /// holds after that is resent, and the resend is acknowledged as a duplicate.
    func replayACKsForCommittedSegments() {
        for id in self.ledger.committedOrTerminalSegmentIDs(within: Self.ackReplayWindow) {
            self.sendACK(id: id)
        }
    }

    static let ackReplayWindow: TimeInterval = 24 * 60 * 60
}

private extension WatchRelayReceiver {
    func incomingURL(for id: UUID) -> URL {
        self.stagingRootURL
            .appendingPathComponent(Self.incomingDirectoryName, isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func committedURL(for id: UUID) -> URL {
        self.stagingRootURL.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func noteWatchIntake(id: UUID, directory: URL) {
        guard let intake = self.intake else { return }
        let manifestURL = directory.appendingPathComponent(WatchSegmentBundleCodec.manifestFilename)
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? WatchSegmentBundleCodec.decodeManifest(from: data) else {
            watchRelayReceiverLog.error("watch intake manifest unreadable id=\(id.uuidString, privacy: .public)")
            return
        }
        intake.recordWatch(id: id, duration: manifest.duration, lost: manifest.lost, now: Date())
    }

    func sendACK(id: UUID) {
        let ack = WatchRelayACK.userInfo(id: id)
        self.session.transferUserInfo(ack)
        if self.session.isReachable {
            self.session.sendMessage(ack)
        }
    }
}
