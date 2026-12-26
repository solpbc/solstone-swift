// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit
import WebKit
import os

nonisolated enum NoticeVisibleRead {
    static let script = "(function(){try{var fn=window.__solstoneVisibleNoticeId;if(typeof fn!==\"function\")return null;var id=fn();return typeof id===\"string\"?id:null;}catch(e){return null;}})()"

    static func noticeID(_ value: Any?) -> String? {
        guard let text = value as? String, NoticeLiveID.isNotice(text) else { return nil }
        return text
    }
}

/// The journal page currently on screen.
/// - `cachedVisibleNoticeID()` is synchronous (zero JS evaluation) for `willPresent`,
///   reading the confirmed selection reported by `JournalImportHost` and clearing on
///   cover, departure, process termination, or `null` selection.
/// - `matched(_:budget:)` is used off the `willPresent` hot path for live-poll arrivals
///   and falls back to a single bounded `window.__solstoneVisibleNoticeId()` evaluation.
@MainActor
enum NoticeJournalSurface {
    nonisolated static let sampleBudget: Duration = .seconds(1)

    private struct Entry {
        weak var webView: WKWebView?
        weak var admission: DashboardAdmission?
        var confirmedVisibleID: String?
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
        let priorID = self.entries[key]?.confirmedVisibleID
        self.entries[key] = Entry(webView: webView, admission: admission, confirmedVisibleID: priorID)
        self.generation &+= 1
    }

    static func detach(_ webView: WKWebView) {
        self.prune()
        if self.entries.removeValue(forKey: ObjectIdentifier(webView)) != nil {
            self.generation &+= 1
        }
    }

    static func setConfirmedVisibleNoticeID(_ id: String?, for webView: WKWebView) {
        self.prune()
        let key = ObjectIdentifier(webView)
        guard var entry = self.entries[key], entry.webView === webView else { return }
        let validated = id.flatMap { NoticeLiveID.isNotice($0) ? $0 : nil }
        guard entry.confirmedVisibleID != validated else { return }
        entry.confirmedVisibleID = validated
        self.entries[key] = entry
    }

    static func clearConfirmedVisibleNoticeID(for webView: WKWebView) {
        self.setConfirmedVisibleNoticeID(nil, for: webView)
    }

    static func clearConfirmedVisibleNoticeIDIfDeparted(path currentPath: String, for webView: WKWebView) {
        self.prune()
        let key = ObjectIdentifier(webView)
        guard let currentID = self.entries[key]?.confirmedVisibleID else { return }
        if !NoticeRecovery.pageMatches(current: currentPath, destination: "/app/notifications/\(currentID)") {
            self.setConfirmedVisibleNoticeID(nil, for: webView)
        }
    }

    /// Synchronous confirmed visible notice ID on an active, uncovered journal surface.
    /// Returns `nil` when inactive, covered, hidden, or unconfirmed (fail-open for alerts).
    static func cachedVisibleNoticeID(
        appState: UIApplication.State = UIApplication.shared.applicationState
    ) -> String? {
        for entry in self.eligiblePages(appState: appState) {
            if let id = entry.confirmedVisibleID, NoticeLiveID.isNotice(id) {
                return id
            }
        }
        return nil
    }

    /// True only when this exact id is the rendered detail on an active uncovered page.
    /// Unknown stays false.
    static func matched(_ id: String, budget: Duration = sampleBudget) async -> Bool {
        guard NoticeLiveID.isNotice(id) else { return false }
        let candidates = self.eligiblePages()
        guard !candidates.isEmpty else { return false }
        if candidates.contains(where: { $0.confirmedVisibleID == id }) {
            return true
        }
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
        // One that assistive tech is kept from has something over it, such as a page the owner
        // opened on top of the journal.
        guard !page.isHidden, !page.accessibilityElementsHidden else { return false }
        guard let window = page.window, !window.isHidden else { return false }
        if let scene = window.windowScene, scene.activationState != .foregroundActive {
            return false
        }
        return true
    }

    private static func eligiblePages(
        appState: UIApplication.State = UIApplication.shared.applicationState
    ) -> [Entry] {
        self.prune()
        guard appState == .active else { return [] }
        let active = self.entries.values.filter { entry in
            guard let page = entry.webView else { return false }
            return self.allowsSample(page: page, admission: entry.admission, appState: appState)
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

private final class NoticeSampleOnce: Sendable {
    private let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)

    func resume(_ continuation: CheckedContinuation<String?, Never>, returning value: String?) {
        let first = self.resumed.withLock { state in
            if state { return false }
            state = true
            return true
        }
        if first {
            continuation.resume(returning: value)
        }
    }
}
