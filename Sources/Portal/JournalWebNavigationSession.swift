// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated let journalWebLog = Logger(subsystem: "app.solstone.swift", category: "journalweb")

enum JournalWebLoopbackResponseDecision: Sendable, Equatable {
    case allow
    case cancel
}

@MainActor
final class JournalWebNavigationSession {
    private struct LastRequest: Equatable {
        let url: URL
        let reloadToken: Int
        let navigationToken: Int
    }

    private enum AttemptPhase {
        case loading
        case loaded
        case terminalError
    }

    private static let interruptedDomain = "WebKitErrorDomain"
    private static let interruptedCode = 102
    private static let unknownGeneration = -1

    private let timeout: Duration
    private let sleep: @Sendable (Duration) async -> Void
    private let clock: @MainActor () -> ContinuousClock.Instant
    private let restoreLoopbackCookie: @MainActor () async -> Void
    private let load: @MainActor (URLRequest) -> AnyObject?
    private let currentURL: @MainActor () -> URL?
    private let setState: @MainActor (JournalWebPresentation.LoadState) -> Void
    private let diagnosticLog: DiagnosticLog?
    private let localeLanguage: @Sendable () -> String

    private var boundTask: Task<Void, Never>?
    private var generation = 0
    private var currentNavigation: AnyObject?
    private var expectedNavigation: AnyObject?
    // Strong retired references prevent object-identity address reuse while stale
    // callbacks can still arrive. This grows with superseded loads in one sheet
    // lifetime and is released wholesale on teardown.
    private var retiredNavigations: [ObjectIdentifier: AnyObject] = [:]
    private var unkeyedCallbacksSealed = false
    private var attemptPhase: AttemptPhase = .loading
    private var liveAuthority: JournalWebNavigationPolicy.Authority?
    private var lastRequest: LastRequest?
    private var isTornDown = false
    private var restoreAfterHandoff = false
    private var recoveryStamp: ContinuousClock.Instant?
    private var recoveryInFlight = false

    init(
        timeout: Duration = .seconds(20),
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        clock: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        restoreLoopbackCookie: @escaping @MainActor () async -> Void = { },
        load: @escaping @MainActor (URLRequest) -> AnyObject?,
        currentURL: @escaping @MainActor () -> URL? = { nil },
        setState: @escaping @MainActor (JournalWebPresentation.LoadState) -> Void,
        diagnosticLog: DiagnosticLog? = nil,
        localeLanguage: @escaping @Sendable () -> String = { AppStrings.language }
    ) {
        self.timeout = timeout
        self.sleep = sleep
        self.clock = clock
        self.restoreLoopbackCookie = restoreLoopbackCookie
        self.load = load
        self.currentURL = currentURL
        self.setState = setState
        self.diagnosticLog = diagnosticLog
        self.localeLanguage = localeLanguage
    }

    var isLoaded: Bool {
        !self.isTornDown && self.attemptPhase == .loaded
    }

    /// Records a completed in-document `#fragment` transition on the live document without
    /// arming a document-reload timeout or leaving the loading veil stuck over the page.
    func noteSameDocumentNavigation(url: URL, reloadToken: Int, navigationToken: Int = 0) {
        guard !self.isTornDown else { return }
        self.cancelBound()
        self.retire(self.currentNavigation)
        self.retire(self.expectedNavigation)
        self.currentNavigation = nil
        self.expectedNavigation = nil
        self.lastRequest = LastRequest(url: url, reloadToken: reloadToken, navigationToken: navigationToken)
        self.liveAuthority = JournalWebNavigationPolicy.authority(for: url)
        self.attemptPhase = .loaded
        self.setState(.loaded)
    }

    func requestLoad(url: URL, reloadToken: Int, navigationToken: Int = 0) {
        guard !self.isTornDown else { return }
        let request = LastRequest(url: url, reloadToken: reloadToken, navigationToken: navigationToken)
        guard self.lastRequest != request else { return }

        self.retire(self.currentNavigation)
        self.retire(self.expectedNavigation)
        let previousRequest = self.lastRequest
        self.lastRequest = request
        self.liveAuthority = JournalWebNavigationPolicy.authority(for: url)

        if let previousRequest, previousRequest.url != url {
            self.emit("reload_rotation", detail: "generation=\(self.generation)")
        } else if let previousRequest, previousRequest.reloadToken != reloadToken {
            self.emit("retry", detail: "generation=\(self.generation)")
        }

        self.issueProgrammaticLoad(URLRequest(url: url))
    }

    @discardableResult
    func decidePolicy(for request: URLRequest, frame: JournalWebNavigationPolicy.Frame) -> JournalWebNavigationPolicy.Decision {
        guard !self.isTornDown else { return .cancel }
        let decision = JournalWebNavigationPolicy.decision(
            requestURL: request.url,
            httpMethod: request.httpMethod,
            frame: frame,
            liveAuthority: self.liveAuthority
        )
        let schemeClass = JournalWebNavigationPolicy.schemeClass(for: request.url).rawValue
        let hostPortMatch = JournalWebNavigationPolicy.hostPortMatches(
            requestURL: request.url,
            liveAuthority: self.liveAuthority
        )

        switch decision {
        case .allow:
            self.emit(
                "policy_allow",
                detail: AppStrings.ios_portal_schemeclasshostportmatchgeneration("\(schemeClass)", "\(hostPortMatch)", "\(self.generation)")
            )
        case .cancel:
            self.emit(
                "policy_cancel",
                detail: AppStrings.ios_portal_schemeclasshostportmatchgeneration("\(schemeClass)", "\(hostPortMatch)", "\(self.generation)")
            )
        case .rewrite(let rewrittenURL):
            if self.attemptPhase == .terminalError {
                self.emit(
                    "policy_rewrite_suppressed_terminal_error",
                    detail: AppStrings.ios_portal_schemeclasshostportmatchgeneration("\(schemeClass)", "\(hostPortMatch)", "\(self.generation)")
                )
                return decision
            }
            self.emit(
                "policy_rewrite",
                detail: AppStrings.ios_portal_schemeclasshostportmatchgeneration("\(schemeClass)", "\(hostPortMatch)", "\(self.generation)")
            )
            self.retire(self.currentNavigation)
            self.retire(self.expectedNavigation)
            self.issueProgrammaticLoad(JournalWebNavigationPolicy.replacementRequest(from: request, rewrittenURL: rewrittenURL))
        case .openExternally:
            self.emit(
                "policy_open_externally",
                detail: AppStrings.ios_portal_decidepolicy("\(schemeClass)", "\(self.generation)")
            )
            if self.boundTask != nil {
                self.restoreAfterHandoff = true
            }
        }

        return decision
    }

    @discardableResult
    func decideLoopbackResponse(
        isMainFrame: Bool,
        httpStatus: Int?,
        refusalHeader: String?,
        responseURL: URL?,
        stillCurrent: @escaping @MainActor () -> Bool
    ) -> JournalWebLoopbackResponseDecision {
        guard !self.isTornDown else { return .cancel }

        // Every marked 403 takes this path, including reason `oversize`.
        // The pinned proxy marks oversize; an unmarked 431 is not this signal.
        guard isMainFrame, httpStatus == 403, let refusalHeader else {
            return .allow
        }

        guard let responseURL else {
            return .cancel
        }

        guard !self.recoveryInFlight else {
            return .cancel
        }

        let reason = refusalHeader
        if let stamp = self.recoveryStamp, stamp.duration(to: self.clock()) <= .seconds(10) {
            self.cancelBound()
            self.retire(self.currentNavigation)
            self.retire(self.expectedNavigation)
            self.unkeyedCallbacksSealed = true
            self.attemptPhase = .terminalError
            self.setState(.error(message: JournalWebPresentation.loadFailureMessage))
            self.emit(
                "loopback_give_up",
                severity: .error,
                detail: "generation=\(self.generation) reason=\(reason)"
            )
            return .cancel
        }

        self.recoveryInFlight = true
        self.recoveryStamp = self.clock()
        self.emit("loopback_recovery", detail: "generation=\(self.generation) reason=\(reason)")
        Task { @MainActor [weak self] in
            if responseURL.host == "127.0.0.1" {
                await self?.restoreLoopbackCookie()
            }
            self?.recoveryInFlight = false
            guard let self, !self.isTornDown, stillCurrent() else { return }
            self.loadInCurrentView(URLRequest(url: responseURL))
        }
        return .cancel
    }

    func loadInCurrentView(_ request: URLRequest) {
        guard !self.isTornDown else { return }
        self.retire(self.currentNavigation)
        self.retire(self.expectedNavigation)
        self.issueProgrammaticLoad(request)
    }

    func needsLocaleReload(
        for request: URLRequest,
        frame: JournalWebNavigationPolicy.Frame
    ) -> Bool {
        guard frame == .main,
              let tag = JournalRequestLocale.headerValue(for: self.localeLanguage()),
              JournalWebNavigationPolicy.hostPortMatches(requestURL: request.url, liveAuthority: self.liveAuthority),
              JournalWebNavigationPolicy.isRewritableMethod(request.httpMethod)
        else {
            return false
        }
        // Same-document `#fragment` transitions reuse a document that already carries
        // `X-Solstone-Locale` and its injected fetch/XHR locale wrapper; reloading would
        // cancel the hash change or stall without firing document-load callbacks.
        if JournalWebNavigationPolicy.isSameDocumentFragmentNavigation(
            from: self.currentURL() ?? self.lastRequest?.url,
            to: request.url
        ) {
            return false
        }
        return request.value(forHTTPHeaderField: JournalRequestLocale.headerName) != tag
    }

    func noteOpenRejected() {
        self.emit("open_rejected", detail: "generation=\(self.generation)")
    }

    func didStart(navigation: AnyObject?) {
        guard !self.isTornDown else { return }
        if self.attemptPhase == .terminalError {
            self.emit("start_ignored_terminal_error", detail: "generation=\(self.generation)")
            return
        }
        if let navigation, self.isRetired(navigation) {
            self.emit("start_ignored_retired_navigation", detail: "generation=\(self.generation)")
            return
        }
        // WKWebView.load can return nil; without a token, the first start remains
        // accepted and the requestLoad-bound timeout stays the backstop.
        if let expectedNavigation = self.expectedNavigation {
            guard let navigation, navigation === expectedNavigation else {
                self.emit("start_ignored_unexpected_navigation", detail: "generation=\(self.generation)")
                return
            }
            self.expectedNavigation = nil
        }
        let previousGeneration = self.generation
        self.generation += 1
        self.currentNavigation = navigation
        self.unkeyedCallbacksSealed = false
        self.emit(
            "start",
            detail: AppStrings.ios_portal_didstart("\(self.generation)", "\(previousGeneration)")
        )
        self.attemptPhase = .loading
        self.setState(JournalWebPresentation.loadState(for: .started))
        self.armBound(generation: self.generation)
    }

    func didReceiveServerRedirect(navigation: AnyObject?) {
        guard !self.isTornDown else { return }
        self.emit(
            "redirect",
            detail: AppStrings.ios_portal_didreceiveserverredirect("\(self.generation(for: navigation))", "\(self.generation)")
        )
    }

    func didCommit(navigation: AnyObject?) {
        guard !self.isTornDown else { return }
        let navigationGeneration = self.generation(for: navigation)
        self.emit(
            "commit",
            detail: "navigationGeneration=\(navigationGeneration) currentGeneration=\(self.generation)"
        )
        guard self.acceptsTerminalSuccess(navigation: navigation) else { return }
        self.cancelBound()
        self.attemptPhase = .loaded
        self.setState(JournalWebPresentation.loadState(for: .committed))
    }

    func didFinish(navigation: AnyObject?) {
        guard !self.isTornDown else { return }
        let navigationGeneration = self.generation(for: navigation)
        self.emit(
            "finish",
            detail: "navigationGeneration=\(navigationGeneration) currentGeneration=\(self.generation)"
        )
        guard self.acceptsTerminalSuccess(navigation: navigation) else { return }
        self.cancelBound()
        self.attemptPhase = .loaded
        self.setState(JournalWebPresentation.loadState(for: .finished))
    }

    func didFail(navigation: AnyObject?, error: any Error) {
        guard !self.isTornDown else { return }
        let nsError = error as NSError
        let navigationGeneration = self.generation(for: navigation)

        if Self.isCancellationShaped(nsError) {
            self.emit(
                "superseded",
                detail: AppStrings.ios_portal_didfail("\(nsError.domain)", "\(nsError.code)", "\(navigationGeneration)", "\(self.generation)")
            )
            return
        }

        self.emit(
            "failure",
            severity: .error,
            detail: AppStrings.ios_portal_didfail("\(nsError.domain)", "\(nsError.code)", "\(navigationGeneration)", "\(self.generation)")
        )
        guard self.acceptsExplicitFailure(navigation: navigation) else { return }
        self.cancelBound()
        if let navigation {
            self.retire(navigation)
        } else {
            self.unkeyedCallbacksSealed = true
        }
        self.attemptPhase = .terminalError
        self.setState(JournalWebPresentation.loadState(for: .failed(urlErrorCode: nsError.code)))
    }

    func webContentProcessDidTerminate() {
        guard !self.isTornDown else { return }
        self.emit(
            "web_content_process_terminated",
            severity: .error,
            detail: "generation=\(self.generation)"
        )
        self.cancelBound()
        self.retire(self.currentNavigation)
        self.retire(self.expectedNavigation)
        self.currentNavigation = nil
        self.expectedNavigation = nil
        self.unkeyedCallbacksSealed = true
        self.attemptPhase = .terminalError
        self.setState(JournalWebPresentation.loadState(for: .failed(urlErrorCode: NSURLErrorUnknown)))
    }

    func teardown() {
        guard !self.isTornDown else { return }
        self.emit("teardown", detail: "generation=\(self.generation)")
        self.isTornDown = true
        self.restoreAfterHandoff = false
        self.cancelBound()
        self.currentNavigation = nil
        self.expectedNavigation = nil
        self.retiredNavigations.removeAll()
        self.unkeyedCallbacksSealed = true
        self.attemptPhase = .loading
        self.liveAuthority = nil
        self.lastRequest = nil
        self.recoveryStamp = nil
        self.recoveryInFlight = false
    }

    private func armBound(generation: Int) {
        self.cancelBound()
        self.restoreAfterHandoff = false
        self.boundTask = Task { @MainActor in
            await self.sleep(self.timeout)
            guard !Task.isCancelled else { return }
            guard self.generation == generation else { return }
            if self.restoreAfterHandoff {
                self.restoreAfterHandoff = false
                self.retire(self.expectedNavigation)
                self.expectedNavigation = nil
                self.retire(self.currentNavigation)
                self.currentNavigation = nil
                self.unkeyedCallbacksSealed = true
                self.attemptPhase = .loaded
                self.emit("handoff_restored", detail: "generation=\(generation)")
                self.boundTask = nil
                self.setState(.loaded)
                return
            }
            self.attemptPhase = .terminalError
            self.retire(self.expectedNavigation)
            self.expectedNavigation = nil
            self.unkeyedCallbacksSealed = true
            if let currentNavigation = self.currentNavigation {
                self.retire(currentNavigation)
            }
            self.emit(
                "timeout",
                severity: .error,
                detail: AppStrings.ios_portal_armbound_native("\(generation)", "\(self.generation)")
            )
            self.boundTask = nil
            self.setState(JournalWebPresentation.loadState(for: .failed(urlErrorCode: NSURLErrorTimedOut)))
        }
    }

    private func cancelBound() {
        self.boundTask?.cancel()
        self.boundTask = nil
    }

    private func issueProgrammaticLoad(_ request: URLRequest) {
        var taggedRequest = request
        taggedRequest.attachJournalLocale(
            matching: self.liveAuthority,
            language: self.localeLanguage()
        )
        let schemeClass = JournalWebNavigationPolicy.schemeClass(for: taggedRequest.url).rawValue
        let port = taggedRequest.url?.port.map { String($0) } ?? "none"
        self.emit(
            "load_requested",
            detail: AppStrings.ios_portal_issueprogrammaticload("\(schemeClass)", "\(port)", "\(self.generation)")
        )
        self.attemptPhase = .loading
        self.unkeyedCallbacksSealed = true
        self.setState(JournalWebPresentation.loadState(for: .started))
        self.armBound(generation: self.generation)
        self.expectedNavigation = self.load(taggedRequest)
    }

    private func acceptsTerminalSuccess(navigation: AnyObject?) -> Bool {
        guard let navigation else {
            return self.currentNavigation == nil && self.acceptsUnkeyedCallback()
        }
        if self.isRetired(navigation) {
            return false
        }
        guard let currentNavigation = self.currentNavigation else { return false }
        return currentNavigation === navigation
    }

    private func acceptsExplicitFailure(navigation: AnyObject?) -> Bool {
        guard let navigation else {
            return self.currentNavigation == nil && self.acceptsUnkeyedCallback()
        }
        if self.isRetired(navigation) {
            return false
        }
        guard let currentNavigation = self.currentNavigation else { return false }
        return currentNavigation === navigation
    }

    private func acceptsUnkeyedCallback() -> Bool {
        // Unknown-key callbacks fail closed while a programmatic load is pending
        // and after terminal errors. The bound remains the backstop, so the veil
        // cannot stick forever.
        !self.unkeyedCallbacksSealed
    }

    private func generation(for navigation: AnyObject?) -> Int {
        if let navigation, self.isRetired(navigation) {
            return Self.unknownGeneration
        }
        guard let navigation,
              let currentNavigation = self.currentNavigation,
              navigation === currentNavigation
        else {
            return Self.unknownGeneration
        }
        return self.generation
    }

    private func retire(_ navigation: AnyObject?) {
        guard let navigation else { return }
        self.retiredNavigations[ObjectIdentifier(navigation)] = navigation
    }

    private func isRetired(_ navigation: AnyObject) -> Bool {
        self.retiredNavigations.values.contains { retiredNavigation in
            retiredNavigation === navigation
        }
    }

    private static func isCancellationShaped(_ error: NSError) -> Bool {
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled {
            return true
        }
        return error.domain == Self.interruptedDomain && error.code == Self.interruptedCode
    }

    private func emit(
        _ event: String,
        severity: DiagnosticSeverity = .info,
        detail: String? = nil
    ) {
        let detailText = detail ?? ""
        switch severity {
        case .info:
            journalWebLog.info("event=\(event, privacy: .public) \(detailText, privacy: .public)")
        case .warning:
            journalWebLog.warning("event=\(event, privacy: .public) \(detailText, privacy: .public)")
        case .error:
            journalWebLog.error("event=\(event, privacy: .public) \(detailText, privacy: .public)")
        }
        self.diagnosticLog?.append(
            category: .journal,
            severity: severity,
            message: event,
            detail: detail
        )
    }
}
