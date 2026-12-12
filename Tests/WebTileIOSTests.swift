// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit
import Testing
@testable import solstone_swift

// The iPhone and iPad ways into a tile: the link, the dashboard bridge, and the tile's own
// admission. Every fixture here is made up.

private let tileA = "tl_0123456789abcdef01234567"

@MainActor
private final class NoIntake: JournalImportIntake {
    func take(_ providers: [any ShareItemProvider], names: [String], handoff: ShareImportHandoff) async -> JournalImportIntakeResult {
        JournalImportIntakeResult()
    }

    func state(of item: UUID) async -> JournalImportItemState { .gone }
}

@Suite("Web Tile on iPhone and iPad", .serialized)
@MainActor
struct WebTileIOSTests {
    private let documentID = UUID().uuidString.lowercased()

    private func host() throws -> JournalImportHost {
        let host = try #require(JournalImportHost(entryURL: URL(string: "http://127.0.0.1:54321/")!, intake: NoIntake()))
        host.tileContract = try #require(JournalTileContract.packaged())
        return host
    }

    private func packet(_ message: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["documentId": documentID, "message": message])
        return try #require(String(data: data, encoding: .utf8))
    }

    private func decode(_ reply: Result<String, JournalImportHost.Refusal>) throws -> [String: Any] {
        let text = try reply.get()
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func protectedDataLossReachesTheColdOpenerWithOrWithoutDeviceUnlock() async {
        let opener = WebTileOpener.shared
        let saved = opener.admission.preference
        defer { opener.admission.preference = saved }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        opener.admission.preference = preference
        for enabled in [false, true] {
            if enabled { await preference.setEnabled(true) }
            #expect(opener.admission.enabled == enabled)
            #expect(!opener.isShowing)
            let before = opener.flow.ticket
            NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
            #expect(opener.flow.ticket != before)
            #expect(!opener.admission.admitted)
        }
    }

    @Test func theFirstTileObservesTimeAwayBeforeItsCoverAppears() async {
        let opener = WebTileOpener.shared
        let saved = opener.admission.preference
        let interval = opener.admission.interval
        defer {
            opener.admission.revoke()
            opener.admission.preference = saved
            opener.admission.interval = interval
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in
            // System authentication itself moves the scene to inactive.
            opener.pendingScenePhaseChanged(.inactive)
            return true
        }
        opener.admission.preference = preference
        #expect(await preference.setEnabled(true))
        enum Event { case foreground, immediate, expired, shortTrip, stillAway }
        for event in [Event.foreground, .immediate, .expired, .shortTrip, .stillAway] {
            opener.admission.revoke()
            preference.journalInterval = (event == .foreground || event == .immediate) ? 0 : 60
            let proof = await opener.admit(entry: .card, journalLockOn: true)
            let shouldOpen = event == .foreground || event == .shortTrip || event == .stillAway
            let now = Date.now
            await exerciseDelayedTile(proof, shouldOpen: shouldOpen) {
                opener.pendingScenePhaseChanged(.active, at: now)
                guard event != .foreground else { return }
                opener.pendingScenePhaseChanged(.background, at: now)
                if event != .stillAway {
                    opener.pendingScenePhaseChanged(.active, at: now.addingTimeInterval(event == .expired ? 60 : 1))
                }
            }
            #expect(opener.admission.admitted == shouldOpen)
            if event == .stillAway {
                opener.admission.returned(at: now.addingTimeInterval(60))
                #expect(!opener.admission.admitted)
            }
        }
    }

    @Test func theFirstDashboardPackageObservesAnImmediateJournalLockWithoutDeviceUnlock() async {
        let opener = WebTileOpener.shared
        let saved = opener.admission.preference
        let interval = opener.admission.interval
        defer {
            opener.admission.preference = saved
            opener.admission.interval = interval
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in false }
        opener.admission.preference = preference
        for (lockOn, seconds) in [(true, 0), (true, 60), (false, 0)] {
            preference.journalInterval = seconds
            let proof = await opener.admit(entry: .dashboard, journalLockOn: lockOn)
            #expect(!opener.admission.enabled)
            await exerciseDashboardBackground(proof, lockOn: lockOn, interval: seconds)
        }
    }

    @Test func tileLinksParse() {
        #expect(SolstoneDeepLink.parse(URL(string: "solstone://tile/\(tileA)")!) == .tile(tileA))
        #expect(SolstoneDeepLink.parse(URL(string: "solstone://tile/\(tileA)?x=1")!) == nil)
        #expect(SolstoneDeepLink.parse(URL(string: "solstone://tile/tl_UPPER")!) == nil)
        #expect(SolstoneDeepLink.parse(URL(string: "solstone://journal")!) == .journal)
    }

    @Test func theDashboardHearsOfTileOpenOnlyWhileTheJournalHasTiles() throws {
        let host = try host()
        host.tilesAvailable = { false }
        #expect(host.tileTypesLiteral == "[]")
        // Only the journal's real-lock event closes a tile; its every-cover event doesn't.
        #expect(host.adapterScript.contains("'sol-dashboard-lock-engaged'"))
        #expect(!host.adapterScript.contains("sol-dashboard-locked"))
        host.tilesAvailable = { true }
        #expect(host.tileTypesLiteral == #"["tile.open"]"#)
        #expect(host.adapterScript.contains(#"const tileTypes = ["tile.open"];"#))
    }

    @Test func tileOpenAnswersWithItsResult() async throws {
        let host = try host()
        host.tilesAvailable = { true }
        var asked: [String] = []
        host.openTileAction = { tileId, _ in
            asked.append(tileId)
            return .opened
        }
        let reply = try decode(await host.handle(packet: packet(["type": "tile.open", "id": "o-1", "tileId": tileA])))
        #expect(reply["type"] as? String == "tile.result")
        #expect(reply["id"] as? String == "o-1")
        #expect(reply["status"] as? String == "opened")
        #expect(reply["reason"] == nil)

        let malformed = try decode(await host.handle(packet: packet(["type": "tile.open", "id": "o-2", "tileId": "../x"])))
        #expect(malformed["type"] as? String != "tile.result")
        #expect(asked == [tileA])

        // A page that wasn't told `tile.open` exists can't use it.
        host.tilesAvailable = { false }
        let dark = try decode(await host.handle(packet: packet(["type": "tile.open", "id": "o-3", "tileId": tileA])))
        #expect(dark["type"] as? String != "tile.result")
        #expect(asked == [tileA])
    }

    @Test func aTileFromAnUnlockedDashboardStartsUnlocked() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preference = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await preference.setEnabled(true)
        let page = DashboardAdmission(preference: preference)
        let tile = DashboardAdmission(preference: preference)
        tile.admit(from: page)
        #expect(!tile.admitted, "a covered page can't hand its admission on")
        await page.unlock()
        tile.admit(from: page)
        #expect(tile.admitted)
        page.applyPolicy(pinEnabled: false, timeoutSeconds: 300)
        #expect(preference.journalInterval == 300)
    }
}
