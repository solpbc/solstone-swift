// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import WebKit

/// Where the owner was in the journal, so a page the system or a new port took away can be put
/// back there once. It is held in memory only, for one page, and is never stored, logged or sent.
struct JournalPagePlace: Equatable {
    /// What stands in the Search box, searched for already or not. It is only put back there, so
    /// results come back as a search that is yet to be sent.
    struct Draft: Equatable {
        var text: String
        var selectionStart: Int
        var selectionEnd: Int
    }

    /// What the app reads from the page while it is healthy. Nothing else on it is read.
    struct Mark: Equatable {
        var path: String
        var scrollY: Double
        var draft: Draft?
    }

    nonisolated static let longestDraft = 2_000

    /// A view's own name and, where it has one, its day. Never the address the page was at, which
    /// can carry a search, an invite or anything else.
    let path: String
    let mark: Mark?

    /// Nil when the page was somewhere the app has no name for.
    init?(url: URL?, mark: Mark?) {
        guard let path = url.flatMap({ Self.namedPath($0.path) }) else { return nil }
        self.path = path
        self.mark = mark.flatMap { Self.namedPath($0.path) == path ? $0 : nil }
    }

    /// `/app/<view>/` or `/app/<view>/<day>`, or nil.
    nonisolated static func namedPath(_ path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "app", (1...64).contains(parts[1].count),
              parts[1].allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        if parts.count == 3, self.isDay(parts[2]) { return "/app/\(parts[1])/\(parts[2])" }
        return "/app/\(parts[1])/"
    }

    private nonisolated static func isDay(_ text: Substring) -> Bool {
        guard text.count == 8, text.allSatisfy({ $0.isASCII && $0.isNumber }),
              let year = Int(text.prefix(4)), let month = Int(text.dropFirst(4).prefix(2)), let day = Int(text.suffix(2))
        else { return false }
        let calendar = Calendar(identifier: .gregorian)
        return DateComponents(calendar: calendar, year: year, month: month, day: day).isValidDate
    }

    /// The same place on the journal this open is for. An open that is already there keeps its
    /// own address.
    func address(on entryURL: URL) -> URL? {
        if Self.namedPath(entryURL.path) == self.path { return entryURL }
        guard var components = URLComponents(url: entryURL, resolvingAgainstBaseURL: false) else { return nil }
        components.path = self.path
        components.query = nil
        components.fragment = nil
        return components.url
    }
}

/// Reads and restores a `JournalPagePlace` from a script world of the app's own. The page can't
/// see it, call it or hear it, and nothing it says to the app carries content: it only says that
/// something moved, and the app then reads the few things it may.
@MainActor
final class JournalPlaceReader: NSObject, WKScriptMessageHandler {
    nonisolated static let handlerName = "journalPlaceMoved"
    nonisolated static let field = "journal-search-query"
    /// How long after its width changed a page can still be moved by that, in milliseconds.
    nonisolated static let settleTime = 600
    /// What the journal puts on its page while its own lock covers it.
    nonisolated static let cover = "data-dashboard-covered"
    static let world = WKContentWorld.world(name: "journal-place")

    private(set) var mark: JournalPagePlace.Mark?
    /// Whether the page may be read now.
    var isAllowed: @MainActor () -> Bool = { false }
    private weak var webView: WKWebView?
    /// Rises when what was read is forgotten, so a read still on its way counts for nothing.
    private var generation = 0

    static let script = """
        (() => {
          let timer = 0;
          const tell = () => { timer = 0; try { webkit.messageHandlers.\(handlerName).postMessage(null); } catch (_) {} };
          const note = () => { if (!timer) timer = setTimeout(tell, 300); };
          const isField = (node) => node?.id === '\(field)';
          window.addEventListener('scroll', note, { passive: true });
          document.addEventListener('input', (event) => { if (isField(event.target)) note(); }, true);
          document.addEventListener('selectionchange', () => { if (isField(document.activeElement)) note(); });
          // Two things move a page without its owner. A wider one can end above the place they were
          // at. And a journal behind its own lock takes the page's content away until it can check,
          // as it does while it's out of reach. When the width or the content is back and they
          // haven't moved since, so is the place. The app is told nothing of it.
          const covered = '\(cover)';
          const width = () => document.documentElement?.clientWidth ?? 0;
          let last = width();
          let kept = null;
          let settledAt = 0;
          let hasMoved = false;
          const goBack = async () => {
            hasMoved = false;
            if (kept?.width !== last) return;
            const { y, path } = kept;
            for (let turn = 0; turn < 3 && !hasMoved && location.pathname === path; turn += 1) {
              if (Math.abs(window.scrollY - y) <= 1) break;
              window.scrollTo(0, y);
              await new Promise(requestAnimationFrame);
            }
          };
          // This runs before the page has a layout, so its first width is read once there is one.
          const begin = () => { last = width(); };
          document.addEventListener('DOMContentLoaded', () => {
            begin();
            new MutationObserver(() => {
              if (!document.documentElement.hasAttribute(covered)) goBack();
            }).observe(document.documentElement, { attributeFilter: [covered] });
          });
          window.addEventListener('load', begin);
          window.addEventListener('scroll', () => {
            if (width() !== last || document.documentElement.hasAttribute(covered)) return;
            if (!hasMoved && performance.now() < settledAt) return;
            kept = { y: window.scrollY, width: last, path: location.pathname };
          }, { passive: true });
          for (const name of ['touchmove', 'wheel', 'keydown']) {
            window.addEventListener(name, () => { hasMoved = true; }, { capture: true, passive: true });
          }
          window.addEventListener('resize', () => {
            if (width() === last) return;
            last = width();
            settledAt = performance.now() + \(settleTime);
            goBack();
          });
        })();
        """

    static let read = """
        const mark = { path: location.pathname, y: Math.max(0, Math.round(window.scrollY)) };
        const field = /^\\/app\\/search\\/?$/.test(mark.path) ? document.getElementById('\(field)') : null;
        if (field instanceof HTMLInputElement && field.type === 'search' && field.value && field.value.length <= \(JournalPagePlace.longestDraft)) {
          mark.text = field.value;
          mark.start = field.selectionStart ?? field.value.length;
          mark.end = field.selectionEnd ?? field.value.length;
        }
        return mark;
        """

    /// Puts the draft in the empty field it came from, without focusing it or sending anything.
    static let restore = """
        if (location.pathname.replace(/\\/$/, '') !== path.replace(/\\/$/, '')) return false;
        const field = typeof text === 'string' && /^\\/app\\/search\\/?$/.test(path) ? document.getElementById('\(field)') : null;
        if (field instanceof HTMLInputElement && field.type === 'search' && !field.value) {
          field.value = text;
          field.setSelectionRange(start, end);
        }
        // A page that has only just arrived can still be sent to its top by its own first frame.
        for (let turn = 0; turn < 3; turn += 1) {
          window.scrollTo(0, y);
          await Promise.race([
            new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))),
            new Promise((done) => setTimeout(done, 250)),
          ]);
          if (Math.abs(window.scrollY - y) <= 1) break;
        }
        return true;
        """

    func install(in controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world
        ))
        controller.add(self, contentWorld: Self.world, name: Self.handlerName)
    }

    func attach(to webView: WKWebView) { self.webView = webView }

    func teardown() {
        self.forget()
        self.webView?.configuration.userContentController
            .removeScriptMessageHandler(forName: Self.handlerName, contentWorld: Self.world)
        self.webView = nil
    }

    func forget() {
        self.generation += 1
        self.mark = nil
    }

    /// The page is on screen again just as it was, so what was noted on it before still holds.
    func resume(_ mark: JournalPagePlace.Mark?) { self.mark = mark }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.webView === self.webView else { return }
        Task { await self.note() }
    }

    private func note() async {
        guard let webView = self.webView, self.isAllowed() else { return }
        let generation = self.generation
        let result = try? await webView.callAsyncJavaScript(Self.read, arguments: [:], in: nil, contentWorld: Self.world)
        guard generation == self.generation, self.isAllowed(), let values = result as? [String: Any],
              let path = values["path"] as? String, let y = (values["y"] as? NSNumber)?.doubleValue, y.isFinite, y >= 0
        else { return }
        var draft: JournalPagePlace.Draft?
        if let text = values["text"] as? String,
           let start = (values["start"] as? NSNumber)?.intValue, let end = (values["end"] as? NSNumber)?.intValue {
            draft = .init(text: text, selectionStart: start, selectionEnd: end)
        }
        self.mark = .init(path: path, scrollY: y, draft: draft)
    }

    /// True if the page is where the place says and has been put back.
    func putBack(_ place: JournalPagePlace) async -> Bool {
        guard let webView = self.webView, let mark = place.mark else { return false }
        let arguments: [String: Any] = [
            "path": place.path,
            "y": mark.scrollY,
            "text": mark.draft.map { $0.text as Any } ?? NSNull(),
            "start": mark.draft?.selectionStart ?? 0,
            "end": mark.draft?.selectionEnd ?? 0,
        ]
        let generation = self.generation
        let result = try? await webView.callAsyncJavaScript(Self.restore, arguments: arguments, in: nil, contentWorld: Self.world)
        guard result as? Bool == true else { return false }
        // It is where the owner is again, and stays noted until they move.
        if generation == self.generation { self.mark = mark }
        return true
    }
}
