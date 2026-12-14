// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit

/// One application-wide owner across all iPad windows.
@MainActor
@Observable
final class GlowSession {
    private let engine: TransferEngine
    private var lease: (GlowIsolation, Int32)?
    private var owner: UUID?
    private var observer: ObserverManager?
    private var recovering: Task<Void, Never>?
    var issue: String?

    private let mirror: TransferStatusMirror
    var pendingCount: Int { self.mirror.sources["glow"]?.queuedCount ?? 0 }
    var failedCount: Int { self.mirror.sources["glow"]?.attentionCount ?? 0 }
    var waiting: Int { self.pendingCount }
    var needsAttention: Bool { self.failedCount > 0 }

    init(engine: TransferEngine, mirror: TransferStatusMirror) {
        self.mirror = mirror
        self.engine = engine
        Task { [weak self] in
            await engine.registerAttentionHook(sourceKey: "glow") { [weak self] _ in
                await self?.reportConflict()
            }
        }
    }

    private func reportConflict() {
        self.issue = AppStrings.ios_glow_state_sendconflict()
    }

    func recover() {
        guard GlowFeature.enabled, self.owner == nil, self.recovering == nil else { return }
        self.recovering = Task { [engine] in
            defer { self.recovering = nil }
            let issue = await Task.detached { () -> String? in
                var issue: String?
                let root = GlowDraft.root
                guard FileManager.default.fileExists(atPath: root.path) else { return nil }
                do {
                    for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                        where UUID(uuidString: url.lastPathComponent) != nil {
                        do { try await GlowDraft(recovering: url).enqueue(on: engine) }
                        catch { issue = GlowCapture.saveNotice(error) }
                    }
                } catch { issue = GlowCapture.saveNotice(error) }
                return issue
            }.value
            if let issue { self.issue = issue }
        }
    }

    func acquire(_ id: UUID, observer: ObserverManager) async -> Bool {
        guard GlowFeature.enabled, self.owner == nil else { return false }
        self.owner = id
        await self.recovering?.value
        guard await observer.holdForGlow() else {
            self.owner = nil
            return false
        }
        do {
            self.lease = try await Task.detached {
                let isolation = try GlowIsolation(root: AppGroupContainer.rootURL())
                return (isolation, try isolation.begin())
            }.value
            self.observer = observer
            return true
        } catch {
            await observer.releaseGlow()
            self.owner = nil
            self.issue = AppStrings.ios_glow_state_openfailed()
            return false
        }
    }

    func clockChanged(_ id: UUID) {
        guard self.owner == id, let (isolation, _) = self.lease else { return }
        do { try isolation.clockChanged() }
        catch { self.issue = GlowCapture.saveNotice(error) }
    }

    func finish(_ id: UUID, capture: GlowCapture?, hidden: Task<Void, Never>? = nil) {
        guard self.owner == id, let (isolation, fd) = self.lease else { return }
        self.lease = nil
        let background = UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
        Task {
            defer {
                self.owner = nil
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
    }
}
