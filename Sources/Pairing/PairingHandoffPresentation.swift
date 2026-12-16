// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL

enum PairingHandoffPresentation {
    nonisolated static func shouldPresent(
        pairURL: PairURL?, pairURLError: PairURLError?, stagedDraft: String? = nil, presenceCount: Int = 0
    ) -> Bool {
        presenceCount == 0 && (pairURL != nil || pairURLError != nil || stagedDraft != nil)
    }
}

nonisolated enum ExternalPairLinkIntake {
    static func collect(urlContextURLs: [URL], browsingWebURLs: [URL]) -> [URL] {
        urlContextURLs + browsingWebURLs
    }
}

@MainActor
final class ExternalPairLinkQueue {
    static let shared = ExternalPairLinkQueue()

    private var items: [URL] = []

    func enqueue(_ urls: [URL]) {
        self.items.append(contentsOf: urls)
    }

    func enqueue(_ url: URL) {
        self.items.append(url)
    }

    func drain() -> [URL] {
        let drained = self.items
        self.items.removeAll()
        return drained
    }
}

@MainActor
extension ExternalPairLinkIntake {
    static func handle(
        url: URL,
        pairingHandoff: PairingHandoffState,
        appConfig: AppConfig,
        pendingObserverCommand: PendingObserverCommandState = PendingObserverCommandState(),
        pendingJournalOpen: PendingJournalOpenState = PendingJournalOpenState(),
        pendingSocialJoin: PendingSocialJoinState = PendingSocialJoinState(store: MemoryHeldSocialJoinStore()),
        onGarminLink: ((GarminLinkRoute) -> Void)? = nil
    ) {
        // OAuth callbacks are intercepted by ASWebAuthenticationSession; ignore any stray
        // delivery without mutating pairing or journal-link state and without logging the URL.
        if JournalAuthValidation.isOAuthCallbackURL(url) {
            return
        }
        if let garminRoute = GarminLinkRoute.route(url) {
            onGarminLink?(garminRoute)
            return
        }
        // Shared space invites persist independently of `/app/open/...` targets so an
        // ordinary journal link never overwrites or clears a held invite.
        if let socialJoin = SocialJoinLink.parse(url.absoluteString) {
            switch socialJoin {
            case .join(let spaceRef):
                _ = pendingSocialJoin.enqueueJoin(spaceRef: spaceRef)
            case .invalid:
                pendingJournalOpen.showsInvalidLinkNotice = true
            }
            return
        }
        // Journal links remain available while pairing is presented; the shell
        // delivers the pending target once that presentation has ended.
        if let route = JournalLink.route(url) {
            switch route {
            case .open(let path): pendingJournalOpen.open(path: path)
            case .invalid: pendingJournalOpen.showsInvalidLinkNotice = true
            }
            return
        }
        // A tile link runs the tile's open flow, unlock first included; it waits briefly for
        // the connection on a cold launch. A malformed one opens nothing.
        if url.scheme == "solstone", url.host == "tile" {
            if case .tile(let tileId) = SolstoneDeepLink.parse(url) {
                Task { @MainActor in await WebTileOpener.shared.open(tileId: tileId, title: "", entry: .link) }
            }
            return
        }
        if pairingHandoff.stageExternalLink(url, awaitingMarkConfirmation: appConfig.awaitingMarkConfirmation) {
            return
        }
        switch SolstoneDeepLink.parse(url) {
        case .observerStop:
            pendingObserverCommand.command = .stopRequested
        case .journal:
            pendingJournalOpen.open(preserveIfVisible: true)
        case .tile:
            break
        case nil:
            break
        }
    }
}

@MainActor
extension PairingHandoffState {
    @discardableResult
    func stageExternalLink(_ url: URL, awaitingMarkConfirmation: Bool = false) -> Bool {
        if awaitingMarkConfirmation || self.externalLinkAttemptInFlight || self.heldMarkConfirmation || self.pairingInProgress {
            return false
        }

        let rawString = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)

        #if DEBUG && SOLSTONE_SPL2
        guard rawString.hasPrefix("https://go.solstone.app/p#") else { return false }
        self.stagedDraft = rawString
        self.pairURLError = nil
        return true
        #else
        let isAlias = url.scheme?.lowercased() == "solstone" && url.host?.lowercased() == "pair"
        let result: Result<PairURL, PairURLError>?
        if isAlias {
            result = PairAliasNormalizer.canonicalURL(from: rawString).flatMap(UniversalLinkRouter.route)
                ?? .failure(.malformedOuterURL)
        } else {
            result = UniversalLinkRouter.route(url)
        }
        switch result {
        case .success:
            self.stagedDraft = rawString
            self.pairURLError = nil
            return true
        case .failure(let error):
            self.stagedDraft = nil
            self.pairURLError = error
            return true
        case nil:
            return false
        }
        #endif
    }

    @discardableResult
    func applyUniversalLink(_ url: URL) -> Bool {
        guard let result = UniversalLinkRouter.route(url) else {
            return false
        }

        switch result {
        case .success(let pairURL):
            self.pairURL = pairURL
            self.pairURLError = nil
        case .failure(let error):
            self.pairURL = nil
            self.pairURLError = error
        }
        return true
    }
}
