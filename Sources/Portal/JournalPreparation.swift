// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Combine
import SolstoneSPL
import SwiftUI

/// When the app may open the journal's first page out of sight, before the owner asks for it.
///
/// It happens at most once per launch, for a journal that says it can tell a page it isn't being
/// looked at. The page is dropped if it isn't ready in time or isn't used, and asks the journal
/// for nothing in between.
struct JournalPreparation {
    static let isOnByDefault = true
    nonisolated static let capability = "dashboard_continuity"
    /// A parameter of the document's own type. The link passes on only the headers it knows.
    nonisolated static let marker = (name: "solstone-continuity", value: "1")

    /// How long the app has been open, connected and left alone before it starts.
    static let quietDelay: Duration = .seconds(3)
    /// How long the page may take to be ready.
    static let settleLimit: Duration = .seconds(15)
    /// How long a page that is ready waits to be used.
    static let unusedLimit: Duration = .seconds(300)

    /// The one time this launch has been used.
    static var isSpent = false

    var isOn = JournalPreparation.isOnByDefault
    /// Nothing is over the app's first screen.
    var isQuiet: Bool
    /// The size of the pane it will open in, if that isn't the whole window. A page laid out wider
    /// than it is then shown moves as it appears.
    var paneSize: CGSize?
    var quietDelay = JournalPreparation.quietDelay
    var settleLimit = JournalPreparation.settleLimit
    var unusedLimit = JournalPreparation.unusedLimit
    var now: @MainActor () -> Date = { Date() }

    /// When a page was asked for with nobody looking, so that yesterday's is never shown as today.
    struct Start {
        let at: Date
        let now: @MainActor () -> Date
        /// The journal's own time zone, once the page has said.
        var zone: TimeZone?

        /// Everything on the page was read after it was asked for, so if the day is the same now
        /// it was the same throughout.
        var mayBeFromAnotherDay: Bool { Self.mayDiffer(self.at, self.now(), in: self.zone) }

        nonisolated static func mayDiffer(_ start: Date, _ now: Date, in zone: TimeZone?) -> Bool {
            guard now >= start else { return true }
            guard let zone else {
                // Midnight falls on a quarter of an hour in every zone.
                let quarter = 900.0
                return floor(start.timeIntervalSinceReferenceDate / quarter) != floor(now.timeIntervalSinceReferenceDate / quarter)
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            return !calendar.isDate(start, inSameDayAs: now)
        }
    }

    /// Wi-Fi, or the phone's own cellular. Never a hotspot, Low Data Mode or a path the app
    /// doesn't know. The owner's cellular switch for the app needs no rule here, because without
    /// it there is no path.
    nonisolated static func allows(_ path: NetworkPathStatus?) -> Bool {
        guard let path, path.isSatisfied, !path.isConstrained else { return false }
        return path.isCellular || (path.isWiFi && !path.isExpensive)
    }

    nonisolated static func allows(lowPower: Bool, thermal: ProcessInfo.ThermalState) -> Bool {
        !lowPower && (thermal == .nominal || thermal == .fair)
    }

    /// What came back for the document a page is about to show.
    struct Answer: Equatable, Sendable {
        let status: Int
        let isPage: Bool
        /// It says that it knows how to wait. An older one would run as if the owner were looking.
        let hasMarker: Bool
        let sandboxedNoteAsset: URL?

        nonisolated init(_ response: URLResponse) {
            let http = response as? HTTPURLResponse
            let type = (http?.value(forHTTPHeaderField: "Content-Type") ?? "")
                .split(separator: ";", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let values = type.dropFirst().compactMap { parameter -> String? in
                let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return pair.count == 2 && pair[0].lowercased() == JournalPreparation.marker.name ? String(pair[1]) : nil
            }
            self.status = http?.statusCode ?? 0
            self.isPage = type.first?.lowercased() == "text/html"
            self.hasMarker = values == [JournalPreparation.marker.value]
            // Only the journal's inline, script-free note response can stand in for a lock reply.
            if let http, http.statusCode == 200, let url = http.url,
               url.path.hasPrefix("/app/import/api/note-asset/"), url.pathComponents.count == 8,
               ["image/png", "image/jpeg", "image/gif", "image/webp", "application/pdf"].contains(type.first?.lowercased() ?? ""),
               http.value(forHTTPHeaderField: "Content-Security-Policy") == "default-src 'none'; sandbox",
               http.value(forHTTPHeaderField: "Content-Disposition")?.split(separator: ";").first == "inline" {
                self.sandboxedNoteAsset = url
            } else {
                self.sandboxedNoteAsset = nil
            }
        }

        /// Something the journal has and that isn't one of its pages. The link's own word that it
        /// can't reach the journal is no such thing.
        nonisolated var isFile: Bool { !self.isPage && (200..<300).contains(self.status) }
        /// One served with an error still says when it is ready.
        nonisolated var takesPart: Bool { self.isPage && self.hasMarker }
        nonisolated var isAccepted: Bool { (200..<300).contains(self.status) && self.takesPart }
        nonisolated var refusal: StaticString {
            guard (200..<300).contains(self.status) else { return "not-answered" }
            return self.isPage ? "older-journal" : "not-a-page"
        }
    }
}

/// Waits until the app has been open and left alone for a moment on one connection, and opens the
/// journal's page once. It asks the journal nothing first: Home has already read what it can do.
struct JournalPagePreparer: ViewModifier {
    let preparation: JournalPreparation
    /// The connection in use, once the paired journal at the end of it has said its pages can wait.
    let link: SharedSources.Connection?
    /// The same, read at the moment of asking and not when this view was last drawn.
    let currentLink: @MainActor () -> SharedSources.Connection?
    let path: NetworkPathStatus?
    let keeper: JournalPageKeeper
    let prepare: @MainActor (SharedSources.Connection) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermal = ProcessInfo.processInfo.thermalState

    private var isAllowed: Bool {
        JournalPreparation.allows(self.path)
            && JournalPreparation.allows(lowPower: self.lowPower, thermal: self.thermal)
    }

    /// The connection to prepare over now. Another owner, port or connection starts the wait again.
    private var due: SharedSources.Connection? {
        self.preparation.isOn && self.preparation.isQuiet && self.isAllowed && self.scenePhase == .active ? self.link : nil
    }

    func body(content: Content) -> some View {
        content
            .task(id: self.due) {
                if let link = self.due { await self.run(over: link) }
            }
            .onChange(of: self.link) { _, _ in self.keeper.preparedLinkChanged() }
            .onChange(of: self.isAllowed) { _, isAllowed in
                if !isAllowed { self.keeper.abandonPreparation() }
            }
            .onChange(of: self.scenePhase) { _, phase in
                if phase == .background { self.keeper.dropPreparedPageForBackground() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
                .receive(on: RunLoop.main)) { _ in
                self.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
                .receive(on: RunLoop.main)) { _ in
                self.thermal = ProcessInfo.processInfo.thermalState
            }
    }

    private var isStillWanted: Bool {
        !Task.isCancelled && !JournalPreparation.isSpent && !self.keeper.hadMemoryWarning && self.keeper.page == nil
    }

    private func run(over link: SharedSources.Connection) async {
        guard self.isStillWanted else { return }
        try? await Task.sleep(for: self.preparation.quietDelay)
        guard self.isStillWanted, self.currentLink() == link else { return }
        self.prepare(link)
        if self.keeper.preparation != nil { JournalPreparation.isSpent = true }
    }
}
