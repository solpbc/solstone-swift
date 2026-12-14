// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit
import WebKit

/// The journal page currently on screen. Foreground suppression reads
/// `window.__solstoneVisibleNoticeId()` once, in the page world of the main
/// frame. A missing page, a missing function, or a late result does not suppress.
@MainActor
enum NoticeJournalSurface {
    /// One evaluation after a live post is already planned. A result that
    /// arrives later is ignored, and the arrival keeps its alert. This is not a poll.
    nonisolated static let sampleBudget: Duration = .seconds(1)
    /// Bound for the system presentation callback. A miss is unknown, so the
    /// alert stays. This does not wait for layout.
    nonisolated static let foregroundBudget: Duration = .milliseconds(200)

    private struct Entry {
        weak var webView: WKWebView?
        weak var admission: DashboardAdmission?
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]
    private static var generation: UInt64 = 0

    static func attach(_ webView: WKWebView, admission: DashboardAdmission? = nil) {
        self.prune()
        let key = ObjectIdentifier(webView)
        if let existing = self.entries[key],
           existing.webView === webView,
           existing.admission === admission {
            return
        }
        self.entries[key] = Entry(webView: webView, admission: admission)
        self.generation &+= 1
    }

    static func detach(_ webView: WKWebView) {
        self.prune()
        if self.entries.removeValue(forKey: ObjectIdentifier(webView)) != nil {
            self.generation &+= 1
        }
    }

    /// True only when this exact id is the rendered detail on an active uncovered page.
    /// Unknown stays false.
    static func matched(_ id: String, budget: Duration = sampleBudget) async -> Bool {
        guard NoticeLiveID.isNotice(id) else { return false }
        let candidates = self.eligiblePages()
        guard !candidates.isEmpty else { return false }
        let generation = self.generation
        for entry in candidates {
            guard let page = entry.webView else { continue }
            let sample = await self.evaluate(page, budget: budget)
            guard generation == self.generation,
                  let current = self.entries[ObjectIdentifier(page)],
                  current.webView === page,
                  self.allowsSample(page: page, admission: current.admission)
            else { return false }
            if sample == id {
                return true
            }
        }
        return false
    }

    static func allowsSample(
        page: WKWebView,
        admission: DashboardAdmission?,
        appState: UIApplication.State = UIApplication.shared.applicationState
    ) -> Bool {
        guard appState == .active else { return false }
        guard !(admission?.covered ?? DashboardAdmission().covered) else { return false }
        guard !page.isHidden else { return false }
        if let window = page.window {
            guard !window.isHidden else { return false }
            if let scene = window.windowScene, scene.activationState != .foregroundActive {
                return false
            }
        }
        return true
    }

    private static func eligiblePages() -> [Entry] {
        self.prune()
        guard UIApplication.shared.applicationState == .active else { return [] }
        let active = self.entries.values.filter { entry in
            guard let page = entry.webView else { return false }
            return self.allowsSample(page: page, admission: entry.admission)
        }
        return active.sorted { lhs, rhs in
            let leftKey = lhs.webView?.window?.isKeyWindow == true
            let rightKey = rhs.webView?.window?.isKeyWindow == true
            return leftKey && !rightKey
        }
    }

    private static func prune() {
        self.entries = self.entries.filter { $0.value.webView != nil }
    }

    private static func evaluate(_ webView: WKWebView, budget: Duration) async -> String? {
        let once = NoticeSampleOnce()
        return await withCheckedContinuation { continuation in
            let timer = Task { @MainActor in
                try? await Task.sleep(for: budget)
                once.resume(continuation, returning: nil)
            }
            webView.evaluateJavaScript(NoticeVisibleRead.script, in: nil, in: .page) { result in
                timer.cancel()
                let value: Any?
                if case .success(let success) = result {
                    value = success
                } else {
                    value = nil
                }
                once.resume(continuation, returning: NoticeVisibleRead.noticeID(value))
            }
        }
    }
}

private final class NoticeSampleOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<String?, Never>, returning value: String?) {
        self.lock.lock()
        let first = !self.resumed
        self.resumed = true
        self.lock.unlock()
        if first {
            continuation.resume(returning: value)
        }
    }
}
