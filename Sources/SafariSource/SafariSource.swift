// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import os
import SafariServices

/// Owner-facing words for the Safari source. Shared words (state words, block
/// titles) come from `SourceVocabulary` and `LocationVocabulary`.
nonisolated enum SafariVocabulary {
    static let label = AppStrings.ios_safarisource_safari()
    static let valueLine = AppStrings.ios_safarisource_valueline()
    static let stepTurnOn = AppStrings.ios_safarisource_turnontheextension()
    static let stepTurnOnBody = AppStrings.ios_safarisource_oneswitchinsettingsflip()
    static let stepTurnOnBodyWithLink = AppStrings.ios_safarisource_flipallowextensioninsettings()
    static let switchName = AppStrings.ios_safarisource_allowextension()
    static let openSettings = AppStrings.ios_safarisource_opensettings()
    static let notOnYet = AppStrings.ios_safarisource_notonyetifsettings()
    static let settingsByHand = AppStrings.ios_safarisource_insafariopenthepage()
    static let settingsByHandPad = AppStrings.ios_safarisource_insafaritaptheextensions()
    static let stepChooseSites = AppStrings.ios_safarisource_whichsitesdoyouwant()
    static let chooseEverySite = AppStrings.ios_safarisource_shareeverysite()
    static let chooseOneAtATime = AppStrings.ios_safarisource_addsitesoneata()
    static let everySiteBody = AppStrings.ios_safarisource_withallowextensiononset()
    static let everySiteByHand = AppStrings.ios_safarisource_insettingsgotoapps()
    static let everySiteNext = AppStrings.ios_safarisource_onceitssetopenany()
    static let everySiteNextPad = AppStrings.ios_safarisource_onceitssetopenany2()
    static let oneAtATimeOtherWebsites = AppStrings.ios_safarisource_ifallwebsitesorother()
    static let siteField = AppStrings.ios_safarisource_whichsite()
    static let sitePlaceholder = "eff.org"
    static let tapPageMenu = AppStrings.ios_safarisource_pagemenu()
    // On iPad, Safari keeps extensions behind a button in its address bar; its page menu lists none.
    static let tapExtensions = AppStrings.ios_safarisource_extensions()
    static let tapSolstone = AppStrings.ios_push_test_title()
    static let tapAdd = AppStrings.ios_safarisource_addthissite()
    static let tapAlwaysAllow = AppStrings.ios_safarisource_alwaysallow()
    static let safariAsks = AppStrings.ios_safarisource_choosealwaysallowsoit()
    /// On iPhone the page menu opens on its top items; the extensions sit below them.
    static let safariAsksPhone = AppStrings.ios_safarisource_solstoneisfurtherdownthe()
    static let openInSafari = AppStrings.ios_safarisource_openinsafari()
    static let working = AppStrings.ios_safarisource_itsworking()
    static let workingBody = AppStrings.ios_safarisource_yourfirstpagejustcame()
    static let addAnother = AppStrings.ios_safarisource_addorleaveouta()
    static let whileClosed = AppStrings.ios_safarisource_whileclosed()
    static let privateBrowsing = AppStrings.ios_safarisource_privatebrowsing()
    static let activeSubtextPaired = AppStrings.ios_safarisource_activesubtextpaired()
    static let notPaired = AppStrings.ios_safarisource_notpaired()
    static let awaitingMark = AppStrings.ios_safarisource_awaitingmark()
    static let full = AppStrings.ios_safarisource_full()
    static let fullCompact = AppStrings.ios_safarisource_fullcompact()
    static let unreadable = AppStrings.ios_safarisource_unreadable()
    static let unreadableCompact = AppStrings.ios_safarisource_unreadablecompact()
    static let noPageYet = AppStrings.ios_safarisource_nopageyet()
    static let noPageYetPad = AppStrings.ios_safarisource_nopagesfromsafariyet()
    static let waiting = AppStrings.ios_safarisource_waiting()
    static let nothingWaiting = AppStrings.ios_safarisource_nothingwaiting()
    static let deliveryAttention = AppStrings.ios_safarisource_deliveryattention()
    static let extensionOff = AppStrings.ios_safarisource_theextensionisoffturn()
    static let manageInSettings = AppStrings.ios_safarisource_turnitonoroff()
    static let manageInSettingsPad = AppStrings.ios_safarisource_turnitonoroff2()
    static let manageByHand = AppStrings.ios_safarisource_toturnitonor()
    static let manageByHandPad = AppStrings.ios_safarisource_toturnitonor2()

    static func waitingFor(_ site: String) -> String {
        AppStrings.ios_safarisource_waitingforapagefrom("\(site)")
    }

    static func activeSubtext(isJournalPaired: Bool) -> String {
        isJournalPaired ? self.activeSubtextPaired : self.notPaired
    }

    static func lastPage(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        AppStrings.ios_safarisource_calendar("\(CalendarVocabulary.lastCheckedTime(date, now: now, calendar: calendar))")
    }
}

/// What Apple lets the app do about the extension: read its switch and open its page.
/// Both arrived in iOS 26.2. Before that, only the extension's first hello says it's on.
nonisolated enum SafariExtensionControl {
    private static var identifier: String { (Bundle.main.bundleIdentifier ?? "app.solstone.swift") + ".safari" }
    private static let log = Logger(subsystem: "app.solstone.swift", category: "safari")

    static var canOpenSettings: Bool {
        if #available(iOS 26.2, *) { return true }
        return false
    }

    static func isOn() async -> Bool? {
        guard #available(iOS 26.2, *) else { return nil }
        do {
            return try await SFSafariExtensionManager.stateOfExtension(withIdentifier: self.identifier).isEnabled
        } catch {
            let error = error as NSError
            self.log.error("extension state unreadable: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
            return nil
        }
    }

    static func openSettings() async -> Bool {
        guard #available(iOS 26.2, *) else { return false }
        do {
            try await SFSafariSettings.openExtensionsSettings(forIdentifiers: [self.identifier])
            return true
        } catch {
            return false
        }
    }
}

/// The first site the owner names during setup, as a bare host.
nonisolated enum SafariFirstSite {
    static func host(from typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["https://", "http://"] where text.hasPrefix(scheme) {
            text.removeFirst(scheme.count)
        }
        let host = String(text.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix("."),
              host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return host
    }

    /// Safari's own scheme first, so another default browser or a site's app doesn't take it.
    static func urls(for host: String) -> [URL] {
        ["x-safari-https://\(host)", "https://\(host)"].compactMap(URL.init(string:))
    }
}

/// Which setup step the owner is on. Setup lasts until the first page comes in.
nonisolated enum SafariSetUpStep: Equatable, Sendable {
    case turnOn
    case addSite

    init(snapshot: SafariBrowserSnapshot?, extensionOn: Bool?) {
        // The switch says when the system can; before iOS 26.2 only a hello can.
        self = extensionOn ?? (snapshot?.lastContact != nil) ? .addSite : .turnOn
    }

    static func isShown(snapshot: SafariBrowserSnapshot?, everSetUp: Bool = true) -> Bool {
        guard let snapshot else { return !everSetUp }
        return snapshot.lastAccepted == nil && !snapshot.full
    }
}

/// The owner's answer to setup's second step. It only picks which panel shows; an
/// unknown stored value is no answer.
nonisolated enum SafariSetUpChoice: String, Sendable {
    case everySite
    case oneAtATime

    static let storageKey = "safari.setup.choice"
}

/// The Safari source as the app shows it, read from the store the extension writes.
nonisolated private let safariSourceLog = Logger(subsystem: "app.solstone.swift", category: "safari")

@MainActor
@Observable
final class SafariSourceModel {
    static let everSetUpKey = "safari.source.everSetUp"
    static let sawWorkingKey = "safari.setup.sawWorking"

    /// `nil` when the shared store could not be read or before a deferred initial load completes.
    private(set) var snapshot: SafariBrowserSnapshot?
    /// `false` only while a deferred initial load has not yet completed.
    private(set) var hasLoaded: Bool
    /// `nil` where the system can't say.
    private(set) var extensionOn: Bool?
    /// `true` once the extension, real snapshot activity, or persisted setup marker shows Safari was ever set up.
    private(set) var everSetUp: Bool
    private var transferMirror: TransferStatusMirror?
    @ObservationIgnored private var transferEngine: TransferEngine?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let drainHandler: (@Sendable () async -> Bool)?
    @ObservationIgnored private let syncLoad: (() throws -> SafariBrowserSnapshot)?
    @ObservationIgnored private let asyncLoad: (@Sendable () async throws -> SafariBrowserSnapshot)?
    @ObservationIgnored private let readExtensionOn: () async -> Bool?
    @ObservationIgnored private let openSettings: () async -> Bool
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    /// The system's error code from the last failed store read, nil once a read succeeds.
    @ObservationIgnored private(set) var lastLoadError: String?

    init(load: (() throws -> SafariBrowserSnapshot)? = nil,
         loadAsync: (@Sendable () async throws -> SafariBrowserSnapshot)? = nil,
         readExtensionOn: @escaping () async -> Bool? = { await SafariExtensionControl.isOn() },
         openSettings: @escaping () async -> Bool = { await SafariExtensionControl.openSettings() },
         defaults: UserDefaults = .standard,
         drainHandler: (@Sendable () async -> Bool)? = nil,
         deferInitialLoad: Bool = false) {
        self.syncLoad = load
        self.asyncLoad = loadAsync
        self.readExtensionOn = readExtensionOn
        self.openSettings = openSettings
        self.defaults = defaults
        self.drainHandler = drainHandler
        let alreadySetUp = defaults.bool(forKey: Self.everSetUpKey) || defaults.bool(forKey: Self.sawWorkingKey)
        if alreadySetUp, !defaults.bool(forKey: Self.everSetUpKey) {
            defaults.set(true, forKey: Self.everSetUpKey)
        }
        self.everSetUp = alreadySetUp
        self.hasLoaded = !deferInitialLoad
        if !deferInitialLoad {
            self.refresh()
        }
    }

    func bindTransferMirror(_ mirror: TransferStatusMirror) { self.transferMirror = mirror }

    func bindTransferEngine(_ engine: TransferEngine) { self.transferEngine = engine }

    var browserAttentionCount: Int {
        self.transferMirror?.sources["browser"]?.attentionCount ?? 0
    }

    /// Live send-queue bytes for Safari delivery display. Once `transferMirror` has received an
    /// engine snapshot, its live `"browser"` counts prevent stale SQLite `snapshot.queuedBytes`
    /// from flashing `.waiting` after attention items are dropped or delivered.
    var liveQueuedBytesForDisplay: Int {
        guard let mirror = self.transferMirror, mirror.applyCount > 0 else {
            return self.snapshot?.queuedBytes ?? 0
        }
        let browser = mirror.sources["browser"]
        if (browser?.queuedCount ?? 0) == 0 && (browser?.inFlightCount ?? 0) == 0 {
            return 0
        }
        return max(self.snapshot?.queuedBytes ?? 0, Int(browser?.queuedBytes ?? 0), 1)
    }

    /// The same period may be visible in both stores during adoption. Count its identity once.
    /// Excludes attention items: only sealed periods queued to send count as waiting.
    var waitingCount: Int {
        let queued = self.transferMirror?.sources["browser"]
        let local = self.snapshot?.pendingPeriodIDs ?? []
        return (queued?.queuedCount ?? 0)
            + local.subtracting(self.transferMirror?.heldItemIDs ?? []).count
    }

    var failedCount: Int {
        self.transferMirror?.sources["browser"]?.attentionCount ?? 0
    }

    var refusalPacedCount: Int {
        self.transferMirror?.sources["browser"]?.refusalPacedCount ?? 0
    }

    /// Waiting items that no background drain can send right now (queued and unadopted local
    /// periods while `"browser"` is auth-held).
    var unsendableCount: Int {
        let queued = self.transferMirror?.sources["browser"]
        guard queued?.authHeld == true else { return 0 }
        return self.waitingCount
    }

    var hasSendableBacklog: Bool {
        self.waitingCount > self.unsendableCount
    }

    var waitingIsKnown: Bool { self.snapshot != nil }

    private func markEverSetUp() {
        if !self.everSetUp {
            self.everSetUp = true
        }
        if !self.defaults.bool(forKey: Self.everSetUpKey) {
            self.defaults.set(true, forKey: Self.everSetUpKey)
        }
    }

    func refreshExtensionState() async {
        let next = await self.readExtensionOn()
        if next != self.extensionOn { self.extensionOn = next }
        if next == true { self.markEverSetUp() }
    }

    func openExtensionSettings() async -> Bool {
        await self.openSettings()
    }

    func retryFullInbox() async {
        if let drainHandler = self.drainHandler {
            _ = await drainHandler()
        } else if let transferEngine = self.transferEngine {
            _ = await SafariBrowserDelivery.drain(engine: transferEngine)
        }
        await self.refreshAsync()
    }

    func retryBrowserAttention() async {
        guard let transferEngine = self.transferEngine else { return }
        let items = await transferEngine.itemSnapshots(sourceKey: "browser")
        for item in items where item.state == .attention {
            do {
                _ = try await transferEngine.retryAttention(itemID: item.itemID)
            } catch {
                safariSourceLog.error("safari browser attention retry failed item=\(item.itemID.uuidString, privacy: .public) error=\(DiagnosticErrorCode.describe(error), privacy: .public)")
            }
        }
        await transferEngine.kick()
    }

    func browserAttentionIDs() async -> Set<UUID> {
        guard let transferEngine = self.transferEngine else { return [] }
        let items = await transferEngine.itemSnapshots(sourceKey: "browser")
        return Set(items.filter { $0.state == .attention }.map(\.itemID))
    }

    /// Deletes the stuck Safari page batches the owner confirmed. Any that got stuck since then stay.
    func discardBrowserAttention(_ confirmed: Set<UUID>) async {
        guard let transferEngine = self.transferEngine else { return }
        let stuck = await self.browserAttentionIDs()
        for itemID in stuck.intersection(confirmed) {
            await transferEngine.drop(itemID: itemID)
        }
        if let drainHandler = self.drainHandler {
            _ = await drainHandler()
        } else {
            _ = await SafariBrowserDelivery.drain(engine: transferEngine)
        }
        await self.refreshAsync()
    }

    func refresh() {
        self.loadGeneration &+= 1
        let result: Result<SafariBrowserSnapshot, any Error>
        if let syncLoad = self.syncLoad {
            result = Result { try syncLoad() }
        } else {
            result = Result { try SafariBrowserStore().snapshot() }
        }
        let next = self.adopt(result)
        if next != self.snapshot { self.snapshot = next }
        if !self.hasLoaded { self.hasLoaded = true }
    }

    func refreshAsync() async {
        self.loadGeneration &+= 1
        let generation = self.loadGeneration
        let result: Result<SafariBrowserSnapshot, any Error>
        if let asyncLoad = self.asyncLoad {
            do { result = .success(try await asyncLoad()) } catch { result = .failure(error) }
        } else if let syncLoad = self.syncLoad {
            result = Result { try syncLoad() }
        } else {
            result = await Self.loadSnapshotOffMain()
        }
        guard generation == self.loadGeneration else { return }
        let next = self.adopt(result)
        if next != self.snapshot { self.snapshot = next }
        if !self.hasLoaded { self.hasLoaded = true }
    }

    nonisolated static func loadSnapshotOffMain(
        read: @escaping @Sendable () throws -> SafariBrowserSnapshot = { try SafariBrowserStore().snapshot() }
    ) async -> Result<SafariBrowserSnapshot, any Error> {
        await Task.detached(priority: .userInitiated) {
            Result { try read() }
        }.value
    }

    /// Keeps the read's error code for the diagnostics export, and logs a new one.
    private func adopt(_ result: Result<SafariBrowserSnapshot, any Error>) -> SafariBrowserSnapshot? {
        switch result {
        case .success(let snapshot):
            self.lastLoadError = nil
            if snapshot.lastContact != nil || snapshot.lastAccepted != nil || snapshot.heldBytes > 0 {
                self.markEverSetUp()
            }
            return snapshot
        case .failure(let error):
            let code = DiagnosticErrorCode.describe(error)
            if code != self.lastLoadError {
                safariSourceLog.error("browser store unreadable: \(code, privacy: .public)")
            }
            self.lastLoadError = code
            return nil
        }
    }

    /// What the export says when the source needs attention or a store read failed.
    var diagnosticLines: [String] {
        SourceDiagnosticLines.safari(
            attention: SafariSourceStatus(
                snapshot: self.snapshot,
                extensionOn: self.extensionOn,
                hasLoaded: self.hasLoaded,
                everSetUp: true
            ).attention,
            lastLoadError: self.lastLoadError
        )
    }

    /// Whether the extension has ever answered.
    var isSetUp: Bool { self.snapshot?.lastContact != nil }

    /// The Safari source exists only in a build that carries the extension.
    nonisolated static let isBundled: Bool = {
        Bundle.main.builtInPlugInsURL.map {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("SolstoneSafariExtension.appex").path)
        } ?? false
    }()
}

/// What the Safari delivery block renders, preferring transfer attention over idle copy.
nonisolated struct SafariDeliveryPresentation: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case attention
        case waiting
        case nothingWaiting
    }

    let mode: Mode
    let showsNoPageYet: Bool

    init(
        heldBytes: Int,
        queuedBytes: Int,
        browserAttentionCount: Int,
        hasSnapshot: Bool = true,
        hasLastAccepted: Bool = false
    ) {
        if browserAttentionCount > 0 {
            self.mode = .attention
        } else if heldBytes + queuedBytes > 0 {
            self.mode = .waiting
        } else {
            self.mode = .nothingWaiting
        }
        self.showsNoPageYet = hasSnapshot && !hasLastAccepted && self.mode != .attention
    }
}

/// What the Safari tile and page show, from the store.
nonisolated struct SafariSourceStatus: Equatable, Sendable {
    let sourceState: SourceState
    /// The page's full reason; the tile shows `compactAttention`.
    let attention: String?
    var compactAttention: String? {
        switch self.attention {
        case SafariVocabulary.full: SafariVocabulary.fullCompact
        case SafariVocabulary.unreadable: SafariVocabulary.unreadableCompact
        default: self.attention
        }
    }

    init(snapshot: SafariBrowserSnapshot?, extensionOn: Bool? = nil, hasLoaded: Bool = true, everSetUp: Bool = true) {
        guard let snapshot else {
            let effectiveEverSetUp = everSetUp || extensionOn == true
            if !effectiveEverSetUp {
                self.sourceState = .readyToSetUp
                self.attention = nil
            } else if !hasLoaded {
                self.sourceState = .checking
                self.attention = nil
            } else {
                self.sourceState = .needsAttention
                self.attention = SafariVocabulary.unreadable
            }
            return
        }
        if snapshot.lastContact == nil {
            self.sourceState = .readyToSetUp
            self.attention = nil
        } else if extensionOn == false {
            self.sourceState = .off
            self.attention = nil
        } else if !snapshot.confirmed {
            // Pairing and the mark are what let the extension take anything in.
            self.sourceState = .off
            self.attention = nil
        } else if snapshot.full {
            self.sourceState = .needsAttention
            self.attention = SafariVocabulary.full
        } else if snapshot.lastAccepted == nil {
            self.sourceState = .readyToSetUp
            self.attention = nil
        } else {
            self.sourceState = .active
            self.attention = nil
        }
    }
}

nonisolated func safariSourceModel(
    snapshot: SafariBrowserSnapshot?,
    extensionOn: Bool? = nil,
    isJournalPaired: Bool,
    hasLoaded: Bool = true,
    everSetUp: Bool = true
) -> Source {
    let status = SafariSourceStatus(
        snapshot: snapshot,
        extensionOn: extensionOn,
        hasLoaded: hasLoaded,
        everSetUp: everSetUp
    )
    var subtext = status.compactAttention
    if subtext == nil, status.sourceState == .off {
        subtext = extensionOn == false ? SafariVocabulary.extensionOff
            : isJournalPaired ? SafariVocabulary.awaitingMark : SafariVocabulary.notPaired
    }
    return Source(
        id: "safari",
        displayName: SafariVocabulary.label,
        kind: .safari,
        state: status.sourceState,
        isJournalPaired: isJournalPaired,
        activeSubtext: SafariVocabulary.activeSubtext(isJournalPaired: isJournalPaired),
        subtextOverride: subtext,
        attention: status.attention.map { SourceAttention(message: $0) },
        pendingStatus: .nonePending
    )
}
