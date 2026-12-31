// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import SwiftUI
import UIKit

/// The one way into a tile on this device. A `home` card calls `open(tileId:manifestCid:title:)`,
/// `solstone://tile/<id>` calls `open(tileId:title:entry:)`, and the dashboard's `tile.open`
/// calls `openFromDashboard(tileId:page:)`. All of them run the same flow; the shell shows the
/// result in the iPad detail column or a full-screen cover, one tile at a time.
@MainActor
@Observable
final class WebTileOpener: WebTileOpenEnvironment {
    static let shared = WebTileOpener()

    @ObservationIgnored private(set) var flow: WebTileOpenFlow!
    @ObservationIgnored weak var config: AppConfig?

    /// What the tile view shows: the open tile, or one line in its place.
    private(set) var session: WebTileSession?
    /// Where that tile's web view is.
    @ObservationIgnored private(set) var mount = WebTileMount()
    private(set) var notice: String?
    private(set) var tileId: String?
    private(set) var title = ""
    private(set) var origin: String?
    /// Bumped whenever something new is shown, so the shell brings the tile view forward.
    private(set) var shown = 0
    /// Bumped when a previously shown tile is dismissed, so an underlying tiles view refreshes.
    private(set) var dismissCount = 0
    /// Shown as a full-screen cover (iPhone, or the iPad shell at phone width), and from which
    /// presentation anchor. Nil while the iPad detail column shows it.
    var coverAnchor: UUID?
    var presentedCover: UUID?
    var dismissingCover: Bool { presentedCover != nil && presentedCover != coverAnchor }
    @ObservationIgnored private var tilesPageTask: Task<Void, Never>?

    func cancelPendingTilesPage() {
        tilesPageTask?.cancel()
        tilesPageTask = nil
    }
    @ObservationIgnored private var coverAnchors: [(id: UUID, window: ObjectIdentifier?)] = []
    /// A record the tile asked to open, shown over the tile in the cover.
    var record: WebTileRecordPath?

    /// The tile's own unlock: the same switch, cover and timing as a journal view's. Each
    /// journal view keeps its own; this one belongs to the tile.
    let admission = DashboardAdmission()
    @ObservationIgnored private weak var pendingAdmission: DashboardAdmission?

    /// One window's shell: where it can show a tile, and what a tile shown there can ask of it.
    struct Window {
        let navigation: ShellNavModel
        let journal: JournalPageKeeper
        let openJournal: (String) -> Void
        let showRecord: (WebTileRecordPath) -> Void

        var id: ObjectIdentifier { ObjectIdentifier(self.navigation) }
    }

    /// The app's windows, the one last used at the end.
    private var windows: [Window] = []
    /// The window that has the open tile. There is one tile and one web view, so no other shows it.
    private var holder: ObjectIdentifier?
    /// An open that is still under way, and the window it was asked for in.
    @ObservationIgnored private var asking: (request: UUID, tileId: String, window: ObjectIdentifier)?
    @ObservationIgnored private weak var page: DashboardAdmission?
    @ObservationIgnored private var pageRequest: UUID?

    /// How long a link that launched the app waits for its connection to the journal.
    static let linkWait: Duration = .seconds(10)

    /// Input in the tile, for the journal lock's timeout.
    @ObservationIgnored let idle = WebTileIdleWatch()

    private init() {
        flow = WebTileOpenFlow(environment: self, cache: .default())
        admission.changed = { [weak self] in self?.admissionChanged() }
        // The first open can be waiting on the journal before any cover is mounted.
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pendingAdmission?.deviceLocked()
                self?.admission.deviceLocked()
            }
        }
        admission.screenLocked = { [weak self] in self?.flow.lockFired() }
        _ = NotificationCenter.default.addObserver(
            forName: UIScene.didDisconnectNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let scene = notification.object as? UIScene else { return }
            MainActor.assumeIsolated {
                self?.windowClosed(scene.session.persistentIdentifier)
            }
        }
    }

    var isShowing: Bool { tileId != nil }

    // MARK: windows

    func isShowing(in navigation: ShellNavModel) -> Bool {
        isShowing && holder == ObjectIdentifier(navigation)
    }

    func add(_ window: Window) {
        windows.removeAll { $0.id == window.id }
        windows.append(window)
        // A link can open a tile before there is a window to show it.
        if isShowing, holder == nil { holder = window.id }
    }

    /// The owner is in this window, or a link came to it. Neither the link nor a button that asks
    /// for the journal says which window it is for.
    func use(_ navigation: ShellNavModel) {
        guard windows.last?.navigation !== navigation,
              let index = windows.firstIndex(where: { $0.navigation === navigation }) else { return }
        windows.append(windows.remove(at: index))
    }

    /// What nobody asked for in a window goes to the last one used. One that isn't known yet is
    /// just coming up.
    func isLastUsed(_ navigation: ShellNavModel) -> Bool {
        windows.last?.navigation === navigation || !windows.contains { $0.navigation === navigation }
    }

    /// The window is on screen now, in this scene. A shell that was built anew there takes over from
    /// the one before.
    func place(_ navigation: ShellNavModel, inScene sceneID: String) {
        navigation.sceneID = sceneID
        for old in windows where old.navigation.sceneID == sceneID && old.navigation !== navigation {
            windows.removeAll { $0.id == old.id }
            guard holder == old.id else { continue }
            coverAnchor = nil
            holder = ObjectIdentifier(navigation)
            shown += 1
        }
    }

    /// A window that is gone takes its tile along, and one that is still on its way there. Nothing
    /// is left to close it when a lock is due.
    func windowClosed(_ sceneID: String) {
        guard !sceneID.isEmpty else { return }
        for window in windows where window.navigation.sceneID == sceneID {
            if asking?.window == window.id {
                asking = nil
                flow.close(.owner)
                dismissTile()
            }
            if holder == window.id { ownerClosed() }
            windows.removeAll { $0.id == window.id }
        }
    }

    func addCoverAnchor(_ id: UUID, in navigation: ShellNavModel?) {
        coverAnchors.append((id, navigation.map(ObjectIdentifier.init)))
    }

    func removeCoverAnchor(_ id: UUID) {
        coverAnchors.removeAll { $0.id == id }
        if presentedCover == id { presentedCover = nil }
    }

    /// What is on top in this window, and so can present a cover.
    func topCoverAnchor(in navigation: ShellNavModel) -> UUID? {
        coverAnchors.last { $0.window == ObjectIdentifier(navigation) }?.id
    }

    private func window(_ id: ObjectIdentifier?) -> Window? { windows.first { $0.id == id } }

    private func window(inScene sceneID: String?) -> Window? {
        guard let sceneID, !sceneID.isEmpty else { return nil }
        return windows.first { $0.navigation.sceneID == sceneID }
    }

    private func scene(of id: ObjectIdentifier?) -> UIScene? {
        guard let sceneID = window(id)?.navigation.sceneID else { return nil }
        return UIApplication.shared.connectedScenes.first { $0.session.persistentIdentifier == sceneID }
    }

    /// What is about to be shown goes to the window that asked for it, and leaves any other. A
    /// reload or a line in the tile's place wasn't asked for, and stays where the tile is.
    private func settleWindow(for tileId: String) {
        let asked = asking.flatMap { $0.tileId == tileId ? window($0.window)?.id : nil }
        let next = asked ?? holder ?? windows.last?.id
        guard next != holder else { return }
        if let last = window(holder) {
            // The pane that goes there isn't the owner leaving the tile that comes up here.
            beginMove(in: next)
            last.navigation.dismissPresentedTile()
        }
        coverAnchor = nil
        record = nil
        holder = next
    }

    private func opening(
        _ tileId: String, in window: ObjectIdentifier?, _ open: () async -> WebTileOpenResult
    ) async -> WebTileOpenResult {
        let request = UUID()
        asking = window.map { (request, tileId, $0) }
        defer { if asking?.request == request { asking = nil } }
        return await open()
    }

    /// `home` cards: `tileId` is the only input relied on; `manifestCid` and `title` are hints.
    @discardableResult
    func open(tileId: String, manifestCid: String, title: String, in navigation: ShellNavModel?) async -> WebTileOpenResult {
        await open(tileId: tileId, title: title, entry: .card, in: navigation)
    }

    @discardableResult
    func open(
        tileId: String, title: String, entry: WebTileEntry, in navigation: ShellNavModel? = nil
    ) async -> WebTileOpenResult {
        await opening(tileId, in: navigation.map(ObjectIdentifier.init) ?? windows.last?.id) {
            await flow.open(tileId: tileId, title: title, entry: entry)
        }
    }

    /// The dashboard's `open`. `page` is that journal view's own admission: with the device
    /// unlock on, the tile opens only from an unlocked page, and starts unlocked with it.
    func openFromDashboard(tileId: String, page: DashboardAdmission?) async -> WebTileOpenResult {
        self.page = page
        let request = UUID()
        pageRequest = request
        defer { if pageRequest == request { self.page = nil } }
        // A record the tile opened has an unlock of its own, and is in the tile's window.
        let asker = windows.first { $0.journal.admission === page }?.id ?? holder ?? windows.last?.id
        return await opening(tileId, in: asker) {
            await flow.open(tileId: tileId, title: "", entry: .dashboard)
        }
    }

    /// Whether the dashboard may be told `tile.open` exists: the paired journal says it has tiles.
    var tilesAvailable: Bool {
        config?.tilePins.tilesAvailable ?? false
    }

    // MARK: locks and the owner's controls

    private func admissionChanged() {
        guard admission.enabled, !admission.admitted, !admission.prompting else { return }
        flow.lockFired()
    }

    /// A journal page locked: by its button, or because its time ran out, and it doesn't say which.
    /// In another window than the tile's, the time can run out while the owner works in the tile. A
    /// button pressed there makes that window the last one used.
    ///
    /// The page is known by its window's journal, or as a page of its own, like a sheet's, by the scene
    /// it is in. The journal under something else is in no scene.
    func dashboardLocked(by page: DashboardAdmission?, inScene sceneID: String?) {
        if let window = windows.first(where: { $0.journal.admission === page }) ?? window(inScene: sceneID),
           window.id != holder, !isLastUsed(window.navigation) { return }
        admission.revoke()
        flow.lockFired()
    }

    /// Unpaired, or paired with another journal: close the tile and empty the package cache.
    func forgetJournal() {
        flow.lockFired()
        WebTileBlobCache.default()?.forgetJournal()
    }

    /// The owner closed the tile: back, swiping the cover away, or another pane replacing it.
    func ownerClosed() {
        flow.close(.owner)
        dismissTile()
    }

    // MARK: the dashboard lock, kept by the tile

    /// With either lock on (the journal's, or this device's unlock), the tile closes after the
    /// lock's timeout with no input in it (the last policy a journal page sent, else 60
    /// seconds) and on the device locking; with the journal's on, also on leaving the app when
    /// that timeout is zero.
    private var journalLocked: Bool {
        guard let session else { return false }
        return WebTilesState.journalLockOn(session.lockRevision)
    }

    /// The owner used the tile, and with it the journal it lies on.
    func noteActivity() {
        idle.input()
        guard let window = window(holder) else { return }
        // Scrolling with a trackpad is no touch in the window.
        use(window.navigation)
        window.journal.admission.activeHost?.tileUsed()
    }

    /// Input in the tile's page, or in a record it opened. That record can be left behind when another
    /// tile opens in another window, and then counts for nothing.
    func noteActivity(inScene sceneID: String?) {
        if let window = window(inScene: sceneID), window.id != holder { return }
        noteActivity()
    }

    /// The tile whose idle time is being counted. Showing it in another place isn't input.
    @ObservationIgnored private weak var watched: WebTileSession?

    func watchIdle() async {
        if let session, watched !== session { noteActivity() }
        watched = session
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let session else { continue }
            if idle.expired(lockRevision: session.lockRevision, deviceLockOn: admission.enabled,
                            policySeconds: admission.preference.journalInterval) {
                flow.lockFired()
            }
        }
    }

    /// The window is changing shape, and the tile goes from one pane to another. If it is in none
    /// after that, the owner can't see it, and its time away counts.
    func beginMove(limit: Duration = DashboardAdmission.moveLimit) { beginMove(limit: limit, in: holder) }

    private func beginMove(limit: Duration = DashboardAdmission.moveLimit, in window: ObjectIdentifier?) {
        admission.beginMove(limit: limit, in: scene(of: window)) { [weak self] in
            // Another tile, or the same one loaded again, may have taken its place meanwhile.
            guard let self, self.mount.panes.window == nil else { return }
            self.admission.away()
        }
    }

    /// The app sees these changes even when the first package is still loading.
    /// Let DashboardAdmission distinguish the system prompt from a trip away.
    func pendingScenePhaseChanged(_ phase: ScenePhase, at now: Date = .now) {
        if let pendingAdmission {
            pendingAdmission.interval = pendingAdmission.preference.journalInterval ?? 300
            pendingAdmission.handleScenePhase(phase, at: now)
        }
        scenePhaseChanged(phase)
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        Self.applyJournalLock(phase, interval: admission.preference.journalInterval, flow: flow)
    }

    static func applyJournalLock(_ phase: ScenePhase, interval: Int?, flow: WebTileOpenFlow) {
        guard phase == .background, interval == 0, flow.journalLockRequired else { return }
        flow.lockFired()
    }

    /// The device locked: with any lock on, the tile goes at once.
    func deviceLocked() {
        guard journalLocked || admission.enabled else { return }
        flow.lockFired()
    }

    func reload() {
        guard let tileId, WebTileID.isValid(tileId) else { return }
        flow.queueReload(tileId: tileId, title: title)
    }

    func manage() { showTilesPage(in: holder) }

    private func showTilesPage(in id: ObjectIdentifier?) {
        let covered = coverAnchor != nil
        let openJournal = (window(id) ?? windows.last)?.openJournal
        ownerClosed()
        guard covered else { openJournal?("/app/tiles/"); return }
        // Let the cover finish leaving before the journal sheet comes up.
        cancelPendingTilesPage()
        tilesPageTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            openJournal?("/app/tiles/")
        }
    }

    func unpin() {
        guard let tileId, WebTileID.isValid(tileId), let pins = config?.tilePins else { return }
        Task { _ = await pins.unpin(tileID: tileId) }
    }

    /// T5's poll saw a new status while a tile is open.
    func statusChanged() {
        guard let pins = config?.tilePins else { return }
        switch pins.availability {
        case .on, .unreadable: flow.lockRevisionChanged(to: pins.dashboardLockRevision)
        case .off: if pins.answered { flow.tilesOff() }
        case .unknown: break
        }
    }

    // MARK: WebTileOpenEnvironment

    func transport() -> (any WebTileTransport)? {
        guard let pins = config?.tilePins, let route = pins.tileRoute else { return nil }
        return WebTileClient(client: pins.client, identity: route.identity) { [weak pins] in pins?.tileRoute }
    }

    func pairingIdentity() -> String? {
        config?.tilePins.tileRoute?.identity
    }

    func refreshStatus() async {
        await config?.tilePins.checkNow()
    }

    func tilesState(entry: WebTileEntry) async -> WebTilesState {
        guard let pins = config?.tilePins else { return .offline }
        if entry == .link, pins.tileRoute == nil {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: Self.linkWait)
            while pins.tileRoute == nil, clock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        // Until a status read answers, or while offline after a prior read, ask once now.
        if (!pins.answered || pins.availability == .unknown), pins.tileRoute != nil { await pins.checkNow() }
        guard pins.answered else { return .offline }
        switch pins.availability {
        case .on, .unreadable: return .on(lockRevision: pins.dashboardLockRevision)
        case .off: return .off
        case .unknown: return .offline
        }
    }

    func admit(entry: WebTileEntry, journalLockOn: Bool) async -> WebTileAdmission {
        admission.preference.refresh()
        admission.interval = admission.preference.journalInterval ?? 300
        if entry == .dashboard {
            guard admission.enabled else { return .confirm { [admission] in !admission.enabled } }
            guard let page, page.admitted else { return .refused }
            return .confirm { [weak page, admission] in
                guard let page, page.admitted else { return false }
                return admission.admit(from: page)
            }
        }
        if admission.enabled {
            if admission.admitted { return .confirm { [admission] in admission.admitted } }
            let attempt = DashboardAdmission(preference: admission.preference)
            attempt.interval = admission.interval
            pendingAdmission = attempt
            await attempt.unlock()
            guard pendingAdmission === attempt, attempt.admitted else { return .refused }
            return .confirm { [weak self] in
                guard let self, self.pendingAdmission === attempt, attempt.admitted else { return false }
                self.pendingAdmission = nil
                self.admission.interval = attempt.preference.journalInterval ?? 300
                return self.admission.admit(from: attempt)
            }
        }
        if journalLockOn {
            // No device unlock is on: the journal's PIN page is the lock.
            showTilesPage(in: asking?.window ?? holder)
            return .handedToJournal
        }
        return .confirm { [admission] in !admission.enabled }
    }

    private struct DescriptorOrigin: Decodable { let origin: TilePinOrigin? }

    func origin(tileId: String, descriptor: Data) -> String? {
        if let pin = config?.tilePins.pins.first(where: { $0.tileID == tileId }) {
            return HomePinnedTileCard.originLine(pin.origin)
        }
        // Not pinned: where the journal says the package came from. The name in the bar is the
        // tile author's; this line isn't.
        guard let origin = (try? JSONDecoder().decode(DescriptorOrigin.self, from: descriptor))?.origin else { return nil }
        return HomePinnedTileCard.originLine(origin)
    }

    func present(_ session: WebTileSession) {
        settleWindow(for: session.tileId)
        if self.session !== session { self.mount = WebTileMount() }
        self.session = session
        notice = nil
        tileId = session.tileId
        title = session.descriptor.title
        origin = session.origin
        shown += 1
        // The app is still on screen with another window, and says nothing of this one.
        if scene(of: holder)?.activationState == .background { admission.away() }
    }

    func present(notice: WebTileNotice, tileId: String, title: String) {
        settleWindow(for: tileId)
        session = nil
        // Nothing is open any more: the next tile asks for the unlock again.
        admission.endMove()
        admission.revoke()
        self.notice = switch notice {
        case .offline where config?.isPaired == false: AppStrings.ios_onboarding_dependency()
        case .offline: AppStrings.ios_webtile_offline()
        case .closed: AppStrings.ios_webtile_closed()
        case .busy: AppStrings.ios_webtile_busy()
        case .cantOpen: AppStrings.ios_webtile_cantopen()
        }
        self.tileId = tileId
        self.title = title
        origin = nil
        shown += 1
    }

    func dismissTile() {
        let wasShowing = isShowing
        // The tile's unlock lasts only as long as the tile: the next one asks again.
        // The flow only dismisses the ticket that still owns this presentation.
        // Remove its pane synchronously, before a same-id successor can take it.
        window(holder)?.navigation.dismissPresentedTile()
        holder = nil
        admission.endMove()
        admission.revoke()
        session = nil
        notice = nil
        title = ""
        origin = nil
        tileId = nil
        record = nil
        coverAnchor = nil
        if wasShowing {
            dismissCount &+= 1
            config?.tilePins.check()
        }
    }

    func openRecord(_ record: WebTileRecordPath) {
        if let window = window(holder) { window.showRecord(record) } else { self.record = record }
    }

    func tileOpenChanged(_ open: Bool) {
        config?.tilePins.setTileOpen(open)
    }
}

extension WebTileRecordPath: Identifiable {
    var id: String { journalPath }

    /// The path, query and fragment as the journal view takes them.
    var journalPath: String {
        path + (query.map { "?" + $0 } ?? "") + (fragment.map { "#" + $0 } ?? "")
    }
}

/// The tile routes on the paired journal over the loopback tunnel, through the app's capped,
/// ephemeral per-call client: no URL cache, no stored cookies, nothing kept on the device.
@MainActor
final class WebTileClient: WebTileTransport {
    static let maxDescriptorBytes = 512 * 1024
    static let maxBlobBytes = 8 * 1024 * 1024
    /// A `tile_reply` is at most 64 KiB; the relay wrapper adds a little.
    static let maxDataReplyBytes = 80 * 1024
    static let maxControlBytes = 64 * 1024

    let client: AuthenticatedHomeClient
    private let identity: String
    private let route: () -> (port: Int, identity: String)?

    init(client: AuthenticatedHomeClient, identity: String, route: @escaping () -> (port: Int, identity: String)?) {
        self.client = client
        self.identity = identity
        self.route = route
    }

    private func request(_ path: String, method: String, body: Data?, port: Int) throws -> URLRequest {
        guard (1...65535).contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)\(path)"), url.host == "127.0.0.1"
        else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    /// At most this many tile requests in flight at once, as on the Mac, so one tile can't
    /// crowd the tunnel the rest of the app shares.
    static let maxInFlight = 2
    private var inFlight = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if inFlight < Self.maxInFlight {
            inFlight += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { inFlight -= 1 } else { waiting.removeFirst().resume() }
    }

    private func run(
        _ path: String, method: String, body: Data? = nil,
        maxBytes: Int, timeout: Duration = .seconds(30)
    ) async throws -> WebTileHTTPReply {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        // The tunnel may have moved while this call waited for a slot.
        guard let route = route(), route.identity == identity else { throw URLError(.notConnectedToInternet) }
        let request = try request(path, method: method, body: body, port: route.port)
        do {
            let (data, status) = try await client.tilesRequest(request, timeout: timeout, maxBytes: maxBytes)
            return WebTileHTTPReply(status: status, body: data)
        } catch let error as URLError where error.code == .timedOut {
            throw WebTileTimeout()
        }
    }

    func freshState() async -> WebTilesState {
        guard let reply = try? await run("/api/system/status", method: "GET", maxBytes: Self.maxDescriptorBytes, timeout: .seconds(5)),
              reply.status == 200, let status = TilesStatusReading.decode(reply.body) else { return .offline }
        switch status.availability {
        case .on, .unreadable: return .on(lockRevision: status.dashboardLockRevision)
        default: return .off
        }
    }

    func package(tileId: String) async throws -> WebTileHTTPReply {
        guard WebTileID.isValid(tileId) else { throw URLError(.badURL) }
        return try await run("/app/tiles/api/tiles/\(tileId)/package", method: "GET", maxBytes: Self.maxDescriptorBytes)
    }

    func blob(cid: String) async throws -> Data {
        guard cid.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) }), (2...128).contains(cid.utf8.count)
        else { throw URLError(.badURL) }
        let reply = try await run("/app/tiles/api/blobs/\(cid)", method: "GET", maxBytes: Self.maxBlobBytes, timeout: .seconds(60))
        guard reply.status == 200 else { throw WebTileFailure.from(status: reply.status, body: reply.body) }
        return reply.body
    }

    func openSession(tileId: String) async throws -> WebTileHTTPReply {
        let body = try JSONSerialization.data(withJSONObject: ["tile_id": tileId])
        return try await run("/app/tiles/api/sessions/open", method: "POST", body: body, maxBytes: Self.maxControlBytes)
    }

    func data(sessionId: String, body: Data) async throws -> WebTileHTTPReply {
        try await run("/app/tiles/api/sessions/\(sessionId)/data", method: "POST", body: body, maxBytes: Self.maxDataReplyBytes)
    }

    func closeSession(sessionId: String) async {
        _ = try? await run(
            "/app/tiles/api/sessions/\(sessionId)/close", method: "POST", body: Data("{}".utf8),
            maxBytes: Self.maxControlBytes, timeout: .seconds(5)
        )
    }
}
