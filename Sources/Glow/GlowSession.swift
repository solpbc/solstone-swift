// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
import UIKit

nonisolated private let glowSessionLog = Logger(subsystem: "app.solstone.swift", category: "glow")

/// One application-wide owner across all iPad windows.
@MainActor
@Observable
final class GlowSession {
    private let engine: TransferEngine
    private let draftRoot: URL
    private let isolationRoot: URL?
    private let isEnabled: () -> Bool
    private let enqueueDraft: @Sendable (URL, TransferEngine) async throws -> Void
    private var lease: (GlowIsolation, Int32)?
    private(set) var owner: UUID?
    private var retiringOwner: UUID?
    private var pendingAcquires: Set<UUID> = []
    private var cancelledPendingAcquires: Set<UUID> = []
    private var ownerReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var observer: ObserverManager?
    private var recovering: Task<Void, Never>?
    private var finishing: (id: UUID, task: Task<Void, Never>)?
    var issue: String?

    private let mirror: TransferStatusMirror
    private(set) var watchGlowCapability: SourceCapabilityGate.Capability = .unknown
    private(set) var opusGlowCapability: SourceCapabilityGate.Capability = .unknown
    var pendingCount: Int { self.mirror.sources["glow"]?.queuedCount ?? 0 }
    var failedCount: Int { self.mirror.sources["glow"]?.attentionCount ?? 0 }
    var refusalPacedCount: Int { self.mirror.sources["glow"]?.refusalPacedCount ?? 0 }
    var unsendableCount: Int {
        guard let source = self.mirror.sources["glow"] else { return 0 }
        if source.authHeld {
            return source.queuedCount
        }
        if self.watchGlowCapability == .notListed {
            return min(source.queuedCount, source.watchGlowQueuedCount)
        }
        if self.opusGlowCapability == .notListed {
            return min(source.queuedCount, source.opusGlowQueuedCount)
        }
        return 0
    }
    var waiting: Int { self.pendingCount }
    var needsAttention: Bool { self.failedCount > 0 }
    var canRetryAttention: Bool { (self.mirror.sources["glow"]?.retryableGlowCount ?? 0) > 0 }

    func noteWatchGlowCapability(_ capability: SourceCapabilityGate.Capability) {
        self.watchGlowCapability = capability
    }

    func noteOpusGlowCapability(_ capability: SourceCapabilityGate.Capability) {
        self.opusGlowCapability = capability
    }

    init(
        engine: TransferEngine,
        mirror: TransferStatusMirror,
        draftRoot: URL = GlowDraft.root,
        isolationRoot: URL? = nil,
        isEnabled: @escaping () -> Bool = { GlowFeature.enabled },
        enqueueDraft: @escaping @Sendable (URL, TransferEngine) async throws -> Void = { url, engine in
            try await GlowDraft(recovering: url).enqueue(on: engine)
        }
    ) {
        self.mirror = mirror
        self.engine = engine
        self.draftRoot = draftRoot
        self.isolationRoot = isolationRoot
        self.isEnabled = isEnabled
        self.enqueueDraft = enqueueDraft
        Task { [weak self] in
            await engine.registerAttentionHook(sourceKey: "glow") { [weak self] _ in
                await self?.reportConflict()
            }
        }
    }

    private func reportConflict() {
        self.issue = AppStrings.ios_glow_state_sendconflict()
    }

    func retryAttention() async {
        let items = await self.engine.itemSnapshots(sourceKey: "glow")
        for item in items where item.state == .attention && item.manifest.attention?.isRetryableAttention != false {
            do {
                _ = try await self.engine.retryAttention(itemID: item.itemID)
            } catch {
                glowSessionLog.error("glow attention retry failed item=\(item.itemID.uuidString, privacy: .public) error=\(DiagnosticErrorCode.describe(error), privacy: .public)")
            }
        }
        await self.engine.kick()
        let remaining = await self.engine.itemSnapshots(sourceKey: "glow").filter { $0.state == .attention }.count
        if remaining == 0 {
            self.issue = nil
        }
    }

    func attentionIDs() async -> Set<UUID> {
        let items = await self.engine.itemSnapshots(sourceKey: "glow")
        return Set(items.filter { $0.state == .attention }.map(\.itemID))
    }

    /// Removes the stuck glows the owner confirmed. One that got stuck since then stays.
    func discardAttention(_ confirmed: Set<UUID>) async {
        let stuck = await self.attentionIDs()
        for itemID in stuck.intersection(confirmed) {
            await self.engine.drop(itemID: itemID)
        }
        if await self.attentionIDs().isEmpty { self.issue = nil }
    }

    func recover() {
        guard self.isEnabled(), self.owner == nil, self.recovering == nil else { return }
        let root = self.draftRoot
        let enqueueDraft = self.enqueueDraft
        self.recovering = Task { [engine] in
            defer { self.recovering = nil }
            let issue = await Task.detached { () -> String? in
                var issue: String?
                guard FileManager.default.fileExists(atPath: root.path) else { return nil }
                do {
                    for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                        where UUID(uuidString: url.lastPathComponent) != nil || url.lastPathComponent.hasPrefix("retired-") {
                        if url.lastPathComponent.hasPrefix("retired-") {
                            try? FileManager.default.removeItem(at: url)
                            continue
                        }
                        do { try await enqueueDraft(url, engine) }
                        catch {
                            // Only retire takes a draft away, when nothing in it is left to save.
                            // Dispatch does that to a glow already in the queue, even while it's read here.
                            guard FileManager.default.fileExists(atPath: url.path) else {
                                glowSessionLog.notice("glow draft retired during recovery error=\(DiagnosticErrorCode.describe(error), privacy: .public)")
                                continue
                            }
                            issue = GlowCapture.saveNotice(error)
                        }
                    }
                } catch { issue = GlowCapture.saveNotice(error) }
                return issue
            }.value
            if let issue { self.issue = issue }
        }
    }

    func recoverAndWait() async {
        self.recover()
        await self.recovering?.value
    }

    func noteEarlyDismiss(_ id: UUID) {
        if self.owner == id {
            self.retiringOwner = id
        } else if self.pendingAcquires.contains(id) {
            self.cancelledPendingAcquires.insert(id)
        }
    }

    private func clearOwner(_ id: UUID) {
        guard self.owner == id else { return }
        self.owner = nil
        if self.retiringOwner == id {
            self.retiringOwner = nil
        }
        if !self.ownerReleaseWaiters.isEmpty {
            let waiters = self.ownerReleaseWaiters
            self.ownerReleaseWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    func acquire(_ id: UUID, observer: ObserverManager) async -> Bool {
        self.pendingAcquires.insert(id)
        defer {
            self.pendingAcquires.remove(id)
            self.cancelledPendingAcquires.remove(id)
        }
        while true {
            if self.cancelledPendingAcquires.contains(id) {
                return false
            }
            if let current = self.finishing, self.lease == nil {
                await current.task.value
                if self.cancelledPendingAcquires.contains(id) {
                    return false
                }
                if self.finishing?.id == current.id { break }
                continue
            }
            if let retiring = self.retiringOwner, self.owner == retiring {
                await withCheckedContinuation { continuation in
                    self.ownerReleaseWaiters.append(continuation)
                }
                if self.cancelledPendingAcquires.contains(id) {
                    return false
                }
                continue
            }
            break
        }
        guard !self.cancelledPendingAcquires.contains(id), GlowFeature.enabled, self.owner == nil else { return false }
        self.pendingAcquires.remove(id)
        self.owner = id
        await self.recovering?.value
        guard await observer.holdForGlow() else {
            self.clearOwner(id)
            return false
        }
        let isolationRoot = self.isolationRoot
        do {
            self.lease = try await Task.detached {
                let root = try isolationRoot ?? AppGroupContainer.rootURL()
                let isolation = try GlowIsolation(root: root)
                return (isolation, try isolation.begin())
            }.value
            self.observer = observer
            return true
        } catch {
            await observer.releaseGlow()
            self.clearOwner(id)
            self.issue = AppStrings.ios_glow_state_openfailed()
            return false
        }
    }

    func clockChanged(_ id: UUID) {
        guard self.owner == id, let (isolation, _) = self.lease else { return }
        do { try isolation.clockChanged() }
        catch { self.issue = GlowCapture.saveNotice(error) }
    }

    func waitForFinish() async {
        while let current = self.finishing {
            await current.task.value
            if self.finishing?.id == current.id { break }
        }
    }

    func finish(_ id: UUID, capture: GlowCapture?, hidden: Task<Void, Never>? = nil) {
        guard self.owner == id, let (isolation, fd) = self.lease else { return }
        self.lease = nil
        let token = UUID()
        let background = UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
        let task = Task {
            defer {
                if self.finishing?.id == token {
                    self.finishing = nil
                }
                self.clearOwner(id)
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            var draft: GlowDraft?
            do { draft = try await capture?.finish() }
            catch { self.issue = GlowCapture.saveNotice(error) }
            await hidden?.value
            do { try await Task.detached { try isolation.end(fd) }.value }
            catch { self.issue = GlowCapture.saveNotice(error) }
            await self.observer?.releaseGlow()
            self.observer = nil
            if let draft {
                do { try await draft.enqueue(on: self.engine) }
                catch { self.issue = GlowCapture.saveNotice(error) }
            }
        }
        self.finishing = (token, task)
    }
}
