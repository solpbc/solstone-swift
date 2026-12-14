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

    private static weak var page: WKWebView?
    private static var generation: UInt64 = 0

    static func attach(_ webView: WKWebView) {
        guard self.page !== webView else { return }
        self.page = webView
        self.generation &+= 1
    }

    static func detach(_ webView: WKWebView) {
        guard self.page === webView else { return }
        self.page = nil
        self.generation &+= 1
    }

    /// True only when this exact id is the rendered detail. Unknown stays false.
    static func matched(_ id: String, budget: Duration = sampleBudget) async -> Bool {
        guard NoticeLiveID.isNotice(id), self.allowsSample(), let page = self.page else { return false }
        let generation = self.generation
        let sample = await self.evaluate(page, budget: budget)
        guard generation == self.generation, self.page === page, self.allowsSample() else { return false }
        return sample == id
    }

    private static func allowsSample() -> Bool {
        UIApplication.shared.applicationState == .active && !DashboardAdmission().covered
    }

    private static func evaluate(_ webView: WKWebView, budget: Duration) async -> String? {
        let once = NoticeSampleOnce()
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(NoticeVisibleRead.script, in: nil, in: .page) { result in
                let value: Any?
                if case .success(let success) = result {
                    value = success
                } else {
                    value = nil
                }
                once.resume(continuation, returning: NoticeVisibleRead.noticeID(value))
            }
            Task { @MainActor in
                try? await Task.sleep(for: budget)
                once.resume(continuation, returning: nil)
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
