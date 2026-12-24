// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import WebKit

/// A page of an older journal can't say when it is ready to be seen. It has a lock of its own, but
/// it learns of a new PIN only from a read of its own, some time after it is back on screen, and
/// that read may have been under way since before.
///
/// So the app has the journal asked again, after the return and past every cache. With no PIN the
/// page may be seen. With one, its own lock has to have taken that very PIN into account.
enum JournalOlderPage {
    enum Verdict: String {
        /// There is no PIN, or it is being asked for on screen, or the owner has given this one.
        case mayBeSeen
        /// The journal has a PIN, and this page can't be shown to ask for it.
        case lacksPIN
        /// Nothing is known. It can be asked again, and nothing on the page has changed.
        case unknown
    }

    /// `isFresh` is for the page the journal opens on, loaded since the owner came back.
    static func verdict(on webView: WKWebView, isFresh: Bool) async -> Verdict {
        let answer = try? await webView.callAsyncJavaScript(Self.check, arguments: ["limit": 8_000, "isFresh": isFresh], contentWorld: .page)
        return (answer as? String).flatMap(Verdict.init(rawValue:)) ?? .unknown
    }

    /// Whether the page's scripts run at all.
    static func isResponding(_ webView: WKWebView) async -> Bool {
        (try? await webView.evaluateJavaScript("true")) as? Bool == true
    }

    private static let check = """
        if (document.hidden) { return 'unknown'; }
        if (document.readyState === 'loading') {
            await new Promise((done) => document.addEventListener('DOMContentLoaded', done, { once: true }));
        }
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), limit);
        let policy;
        try {
            const reply = await fetch('/api/dashboard-lock', {
                headers: { Accept: 'application/json' }, credentials: 'same-origin', cache: 'no-store',
                redirect: 'error', signal: controller.signal,
            });
            // A journal from before there was a lock has no such address. That alone proves nothing,
            // so the page has to be one of that journal's own, with its list of apps. The lock would
            // be part of that page.
            if (reply.status === 404) {
                if (window.solDashboardLock || document.getElementById('dashboard-lock-screen')
                    || document.querySelector('script[src*="dashboard-lock"]')) { return 'unknown'; }
                return isFresh || document.getElementById('app-rail') ? 'mayBeSeen' : 'lacksPIN';
            }
            if (reply.status !== 200) { return 'unknown'; }
            policy = await reply.json();
        } catch {
            return 'unknown';
        } finally {
            clearTimeout(timer);
        }
        if (typeof policy?.enabled !== 'boolean' || typeof policy.revision !== 'string') { return 'unknown'; }
        if (!policy.enabled) { return 'mayBeSeen'; }

        // Whether the owner has given this very PIN here, read as the page's lock reads it. One that
        // was given in another tab's own name counts for nothing, and neither does one on its way out.
        const isLetIn = ({ journal_id, revision, timeout_seconds }) => {
            try {
                const key = 'solstone:dashboard-grant:' + journal_id;
                let grant = JSON.parse(localStorage.getItem(key));
                if (grant?.privateId) {
                    const own = JSON.parse(sessionStorage.getItem(key));
                    grant = own?.privateId === grant.privateId ? own : null;
                }
                if (grant?.revision !== revision || !Number.isFinite(grant.activity) || grant.leaving) { return false; }
                const age = Date.now() - grant.activity;
                return age >= 0 && age < (timeout_seconds || 60) * 1000;
            } catch {
                return false;
            }
        };
        const lock = window.solDashboardLock;
        const screen = document.getElementById('dashboard-lock-screen');
        if (typeof lock?.heartbeat !== 'function' || typeof lock.refresh !== 'function' || !screen) {
            return document.readyState === 'complete' ? 'lacksPIN' : 'unknown';
        }
        const isLocked = () => document.documentElement.hasAttribute('data-dashboard-covered');
        const isDrawn = (node) => node?.getClientRects().length > 0;
        // Covers the page at once if this isn't the PIN it knows, and otherwise judges what the
        // owner had already been let in to. The page may still be waiting for an answer from
        // before, which would undo that. So it is told again once that has come, and what it reads
        // from then on is newer than the answer above.
        for (let turn = 0; turn < 2; turn += 1) {
            lock.heartbeat(policy.revision);
            const read = lock.refresh();
            // Its own files are missing, or it is in the middle of a change to the PIN.
            if (!read) { return isLocked() ? 'lacksPIN' : 'unknown'; }
            await read;
        }
        lock.heartbeat(policy.revision);
        if (document.hidden) { return 'unknown'; }

        if (!isLocked()) {
            // Being on isn't enough: that can be the last PIN, or a page that wasn't listening.
            if (lock.deviceEnabled) { return 'mayBeSeen'; }
            return isLetIn(policy) ? 'mayBeSeen' : 'lacksPIN';
        }
        const hasFrames = await Promise.race([
            new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(true)))),
            new Promise((done) => setTimeout(() => done(false), 1000)),
        ]);
        const isAsked = lock.deviceEnabled || isDrawn(document.getElementById('dashboard-lock-pin'));
        const isAlone = [...document.body.children].every((node) => node === screen || !isDrawn(node));
        return hasFrames && isLocked() && screen.open && isDrawn(screen) && isAsked && isAlone ? 'mayBeSeen' : 'unknown';
        """
}
