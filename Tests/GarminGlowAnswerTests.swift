// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os
@testable import solstone_swift
import SolstoneSPL
import UIKit
import XCTest

/// The phone's link to one Garmin watch. The watch's side of it is what the test says it hears.
@MainActor
final class GarminGlowLink {
    let device = GarminDeviceDescriptor(uuid: "B8FAA38F-5B48-1113-B6C9-F887021F5113", friendlyName: "Forerunner 970")
    let transport = MockGarminTransport()
    let manager: GarminWatchManager
    /// The time iOS was asked for and hasn't been given back.
    var tasks: Set<UIBackgroundTaskIdentifier> { self.clock.tasks }
    private let clock = Clock()

    private final class Clock {
        var tasks: Set<UIBackgroundTaskIdentifier> = []
        var asked = 0
    }

    init(
        _ root: URL, spool: GarminGlowSpool, delay: TimeInterval = 0.2,
        offer: @escaping @MainActor () async -> GarminGlowOffer? = { nil }
    ) {
        let clock = self.clock
        self.manager = GarminWatchManager(
            contactStore: GarminWatchContactStore(fileURL: root.appendingPathComponent("contact.json")),
            spool: GarminSlabSpool(rootURL: root.appendingPathComponent("slabs", isDirectory: true)) { _ in .committed },
            transport: self.transport,
            ackWatchdogSeconds: 0.2,
            bgDoorbellDelaySeconds: delay,
            startBackgroundTask: { _, _ in
                clock.asked += 1
                let task = UIBackgroundTaskIdentifier(rawValue: clock.asked)
                clock.tasks.insert(task)
                return task
            },
            endBackgroundTask: { clock.tasks.remove($0) },
            glow: GarminGlowCourier(spool: spool, offer: offer)
        )
    }

    /// The answers so far, as text.
    var answers: [String] {
        self.transport.sentAcks.map { sent in
            let data = try? JSONSerialization.data(withJSONObject: sent.payload, options: .sortedKeys)
            return data.map { String(decoding: $0, as: UTF8.self) } ?? "not for a watch"
        }
    }

    func hear(_ message: Data) async {
        await self.manager.processIncomingPayload(device: self.device, rawData: message)
    }

    func wait(_ what: String, line: UInt = #line, until condition: (GarminGlowLink) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(self), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(self), what, line: line)
    }
}

/// The keychain before and after the phone's first unlock, with no pairing in it.
private final class GarminLockableItems: KeyedItems {
    let gateID = UUID().uuidString
    let isLocked = OSAllocatedUnfairLock(initialState: false)

    func read(_ item: KeyedItem) throws -> Data? {
        if self.isLocked.withLock({ $0 }) { throw KeyedStorageError.unavailable }
        return nil
    }

    func write(_ data: Data, to item: KeyedItem, creating: Bool) throws { throw KeyedStorageError.unavailable }
    func removePortable() throws {}
}

/// What a Garmin watch is told, and when. `docs/protocol.md` in the watch app's repo has the form.
@MainActor
final class GarminGlowAnswerTests: XCTestCase {
    private var root: URL!
    private var spool: GarminGlowSpool!
    private var words: GlowTypedWordsPayload!
    private static let revision = String(repeating: "5a", count: 32)
    private let context = #""c":[1,1,"garden","0123456789abcdef","\#(revision)"]"#

    override func setUp() async throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("garmin-answers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        self.spool = GarminGlowSpool(root: self.root.appendingPathComponent("glow")) { _, _ in .wait("no queue") }
        self.words = try GlowTypedWordsPayload(rev: Self.revision, words: (1...45).map { GlowTypedWord(word: "w\($0)", kind: .person, display: "W\($0)") })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: self.root)
    }

    private func link(delay: TimeInterval = 0.2, offer: (@MainActor () async -> GarminGlowOffer?)? = nil) -> GarminGlowLink {
        let known = GarminGlowOffer(glow: true, voice: true, scene: "garden", mark: "0123456789abcdef", words: self.words)
        return GarminGlowLink(self.root, spool: self.spool, delay: delay, offer: offer ?? { known })
    }

    /// The answer for these notes, all of them safe.
    private func safe(_ items: UInt8...) -> String {
        #""g":["# + items.map { #"["\#(String(format: "%02x000000-0000-4000-8000-0000000000%02x", $0, $0))",1,1]"# }.joined(separator: ",") + "]"
    }

    private func slab(asks: UInt8 = GarminSlv3Protocol.flagAckReq, from background: UInt8 = 0) -> Data {
        GarminSlv3Protocol.encodeSlv3(
            flags: GarminSlv3Protocol.flagSegStart | GarminSlv3Protocol.flagSegEnd | asks | background,
            segId: 1, seq: 0, segEpochSec: 1_796_410_000, tzOffsetMin: -420, relMs: 300_000, payload: Data("OggS-1".utf8)
        )
    }

    func testOneAnswerCoversWhatWasHeard() async throws {
        let link = self.link()
        for item in 1...2 { await link.hear(garminGlowNote(UInt8(item), asks: false)) }
        XCTAssertEqual(link.answers, [])
        await link.hear(garminGlowNote(3))
        try await link.wait("one answer") { $0.answers.count == 1 }
        XCTAssertEqual(link.answers, ["{\(self.context),\(self.safe(1, 2, 3)),\"v\":1}"])

        // What was answered isn't answered again. The watch sends eight at a time, so no more than that are.
        for item in 4...13 { await link.hear(garminGlowNote(UInt8(item), asks: item == 13)) }
        try await link.wait("one more") { $0.answers.count == 2 && $0.tasks.isEmpty }
        XCTAssertEqual(link.answers.last, "{\(self.context),\(self.safe(6, 7, 8, 9, 10, 11, 12, 13)),\"v\":1}")
    }

    func testWordsComeInPieces() async throws {
        let link = self.link()
        for piece in 0...3 {
            await link.hear(garminGlowMessage(kind: 5, part: UInt16(piece)))
            try await link.wait("an answer") { $0.answers.count == piece + 1 }
            let rows = (1...45).dropFirst(piece * 20).prefix(20).map { #"["W\#($0)","person"]"# }.joined(separator: ",")
            XCTAssertEqual(link.answers.last, #"{"v":1,"w":["\#(Self.revision)",\#(piece),3,[\#(rows)]]}"#)
        }
    }

    /// Saying that there is no journal, or that there are no words, would have the watch drop its own.
    func testWhatThePhoneDoesNotKnowIsLeftOut() async throws {
        let link = self.link { nil }
        await link.hear(garminGlowMessage(kind: 4))
        await link.hear(garminGlowMessage(kind: 5))
        await link.hear(garminGlowNote(1))
        try await link.wait("three answers") { $0.answers.count == 3 }
        XCTAssertEqual(link.answers, [#"{"v":1}"#, #"{"v":1}"#, "{\(self.safe(1)),\"v\":1}"])

        let unpaired = self.link { .unpaired }
        await unpaired.hear(garminGlowMessage(kind: 4))
        try await unpaired.wait("an answer") { $0.answers.count == 1 }
        XCTAssertEqual(unpaired.answers, [#"{"c":[0,0,"stars","",""],"v":1}"#])
    }

    /// An answer that comes while the watch's background part still runs doesn't wake it.
    func testTheBackgroundIsAnsweredOnceItIsGone() async throws {
        let link = self.link()
        await link.hear(garminGlowNote(1, background: true))
        await link.hear(garminGlowNote(2, background: true))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(link.answers, [])
        try await link.wait("one answer") { $0.answers.count == 1 && $0.tasks.isEmpty }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(link.answers, ["{\(self.context),\(self.safe(1, 2)),\"v\":1}"])
    }

    /// Both are due at the same time. They go one after the other, and the recorder's comes first.
    func testTheRecordersAnswerGoesFirst() async throws {
        let link = self.link()
        await link.hear(garminGlowNote(1, background: true))
        await link.hear(self.slab(from: GarminSlv3Protocol.flagBgOrigin))
        try await link.wait("two answers") { $0.answers.count == 2 && $0.tasks.isEmpty }
        XCTAssertTrue(link.answers[0].contains(#""a":0"#), link.answers[0])
        XCTAssertEqual(link.answers[1], "{\(self.context),\(self.safe(1)),\"v\":1}")

        // A message from the open app says that the background part has gone. Nothing waits for it any more.
        let opened = self.link(delay: 60)
        await opened.hear(garminGlowNote(1, background: true))
        await opened.hear(self.slab(from: GarminSlv3Protocol.flagBgOrigin))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(opened.answers, [])
        await opened.hear(garminGlowNote(2))
        try await opened.wait("two answers") { $0.answers.count == 2 && $0.tasks.isEmpty }
        XCTAssertTrue(opened.answers[0].contains(#""a":0"#), opened.answers[0])
        XCTAssertEqual(opened.answers[1], "{\(self.context),\(self.safe(1, 2)),\"v\":1}")
    }

    /// The background part was still running when it sent the second, so neither answer goes until that is long enough ago.
    func testBothAnswersWaitForTheLastMessage() async throws {
        let link = self.link(delay: 1)
        await link.hear(self.slab(from: GarminSlv3Protocol.flagBgOrigin))
        try await Task.sleep(for: .milliseconds(600))
        await link.hear(garminGlowNote(1, background: true))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(link.answers, [])
        try await link.wait("two answers") { $0.answers.count == 2 && $0.tasks.isEmpty }
        XCTAssertTrue(link.answers[0].contains(#""a":0"#), link.answers[0])
        XCTAssertEqual(link.answers[1], "{\(self.context),\(self.safe(1)),\"v\":1}")
    }

    func testAnAnswerWaitsForTheLink() async throws {
        let link = self.link()
        link.transport.connectionStatus = .notConnected
        await link.hear(garminGlowNote(1))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(link.answers, [])
        XCTAssertTrue(link.tasks.isEmpty)
        link.transport.connectionStatus = .ready
        link.transport.onEvent?(.connectionStatusChanged(deviceUUID: link.device.uuid, status: .ready))
        try await link.wait("the answer") { $0.answers.count == 1 && $0.tasks.isEmpty }
        XCTAssertEqual(link.answers, ["{\(self.context),\(self.safe(1)),\"v\":1}"])
    }

    /// The owner may choose the watch again at any time. What was on its way to it isn't, and it asks again.
    func testAWatchThatIsChosenAgainAsksAgain() async throws {
        let gate = AsyncStream.makeStream(of: Void.self)
        var isFirst = true
        let link = self.link {
            if isFirst {
                isFirst = false
                for await _ in gate.stream { break }
            }
            return nil
        }
        link.transport.parsedSelectionDevice = link.device
        let chosen = try XCTUnwrap(URL(string: "solstone://device"))

        // While an answer is put together.
        await link.hear(garminGlowNote(1))
        try await link.wait("it is being put together") { _ in !isFirst }
        link.manager.handleDeviceSelectionCallback(chosen, appleWatchPaired: false)
        gate.continuation.yield()
        try await link.wait("its time is given back") { $0.tasks.isEmpty }
        XCTAssertEqual(link.answers, [])

        // While one is sent.
        link.transport.simulateSendStall = true
        await link.hear(garminGlowNote(2))
        try await link.wait("it is on its way") { $0.answers.count == 1 }
        link.manager.handleDeviceSelectionCallback(chosen, appleWatchPaired: false)
        link.transport.simulateSendStall = false
        link.transport.capturedCompletions.removeLast()(.success)
        try await link.wait("its time is given back") { $0.tasks.isEmpty }
        await link.hear(garminGlowNote(1))
        try await link.wait("the answer") { $0.answers.count == 2 && $0.tasks.isEmpty }
        XCTAssertEqual(link.answers.last, "{\(self.safe(1)),\"v\":1}")
    }

    func testWhatComesMeanwhileGetsItsOwnAnswer() async throws {
        // While an answer is put together.
        let gate = AsyncStream.makeStream(of: Void.self)
        var isFirst = true
        let link = self.link {
            if isFirst {
                isFirst = false
                for await _ in gate.stream { break }
            }
            return nil
        }
        await link.hear(garminGlowNote(1))
        try await link.wait("the first is being put together") { _ in !isFirst }
        await link.hear(garminGlowNote(2))
        XCTAssertEqual(link.answers, [])
        gate.continuation.yield()
        try await link.wait("two answers") { $0.answers.count == 2 }
        XCTAssertEqual(link.answers, ["{\(self.safe(1)),\"v\":1}", "{\(self.safe(2)),\"v\":1}"])

        // While one is sent.
        link.transport.simulateSendStall = true
        await link.hear(garminGlowNote(3))
        try await link.wait("the third is on its way") { $0.answers.count == 3 }
        await link.hear(garminGlowNote(4))
        XCTAssertEqual(link.answers.count, 3)
        link.transport.simulateSendStall = false
        link.transport.capturedCompletions.removeLast()(.success)
        try await link.wait("the fourth too") { $0.answers.count == 4 && $0.tasks.isEmpty }
        XCTAssertEqual(link.answers.last, "{\(self.safe(4)),\"v\":1}")
    }

    /// Garmin's SDK may never say that a send ended. Nothing more is piled onto it, and what is safe is safe.
    func testASendThatNeverReturns() async throws {
        let link = self.link { nil }
        link.transport.simulateSendStall = true
        await link.hear(garminGlowNote(1))
        try await link.wait("it is stalled") { $0.manager.isLinkStalled && $0.tasks.isEmpty }
        await link.hear(garminGlowNote(2))
        await link.hear(garminGlowNote(3, background: true))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(link.answers.count, 1)
        XCTAssertTrue(link.tasks.isEmpty)
        let standings = await self.spool.standings(of: [garminGlowNote(1), garminGlowNote(2), garminGlowNote(3)])
        XCTAssertEqual(standings.map(\.done), [true, true, true])

        link.transport.simulateSendStall = false
        link.manager.retryStalledLink()
        try await link.wait("it works again") { !$0.manager.isLinkStalled }
        let before = link.answers.count
        await link.hear(garminGlowNote(2)) // the watch asks again
        try await link.wait("the answer") { $0.answers.count == before + 1 }
        XCTAssertEqual(link.answers.last, "{\(self.safe(2)),\"v\":1}")
    }

    /// Nobody opens the app. A message is what makes a glow of the window before, a day after its end went missing.
    func testAMessageADayLaterSendsTheWindowBefore() async throws {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_795_660_000))
        let phone = GarminGlowPhone(self.root, now: { now.withLock { $0 } })
        let link = GarminGlowLink(self.root, spool: phone.spool)
        await link.hear(garminGlowNote(1))
        XCTAssertFalse(link.manager.keptGlow.isEmpty) // the rest of it hasn't come
        now.withLock { $0 += 25 * 3600 }
        await link.hear(garminGlowMessage(kind: 4))
        try await transferTestWaitFor("the glow is in the queue") { await phone.engine.queuedItems.count == 1 }
        try await link.wait("nothing is kept") { $0.manager.keptGlow.isEmpty && $0.tasks.isEmpty }
    }

    func testAPieceThatCannotBeSentIsKeptUntilTheOwnerDropsIt() async throws {
        let phone = GarminGlowPhone(self.root)
        let link = GarminGlowLink(self.root, spool: phone.spool)
        let name = UUID().uuidString.lowercased()
        let parts = self.root.appendingPathComponent("glow/sealed/\(name)/parts", isDirectory: true)
        try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: parts.appendingPathComponent("finish"))
        await link.manager.leaveGlow()
        XCTAssertEqual(link.manager.keptGlow.pieces.map(\.isDamaged), [true])
        let queued = await phone.engine.queuedItems
        XCTAssertTrue(queued.isEmpty)

        // After a launch nobody has looked yet, and until then nothing says that all is in the journal.
        let launched = GarminGlowLink(self.root, spool: GarminGlowPhone(self.root).spool)
        XCTAssertFalse(launched.manager.keptGlow.isEmpty)
        XCTAssertTrue(launched.manager.keptGlow.isUnread)
        await launched.manager.leaveGlow()
        XCTAssertEqual(launched.manager.keptGlow, link.manager.keptGlow)

        await link.manager.deleteGlowPiece(link.manager.keptGlow.pieces[0])
        XCTAssertTrue(link.manager.keptGlow.isEmpty)
        XCTAssertEqual(phone.files("glow"), [])

        // Without a Garmin there is no folder, and nothing to look into.
        let none = GarminGlowLink(self.root, spool: GarminGlowSpool(root: self.root.appendingPathComponent("none")) { _, _ in .letGo })
        XCTAssertTrue(none.manager.keptGlow.isEmpty)
    }

    // MARK: - What the watch may offer

    private func pairing(_ journal: String = "journal", certificate: String = CertlessTrustConstants.leafPEM, ca: String = CertlessTrustFixtures.caPEM) -> StoredPairing {
        StoredPairing(
            instanceID: journal, homeLabel: "Home", relayEndpoint: "https://relay.example.com", fingerprint: "fingerprint",
            clientCertPEM: certificate, clientKeyPEM: "KEY", caChainPEM: ca, relayEnrollment: .unavailable,
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 54321, scope: "")], pairedAt: Date()
        )
    }

    func testTheOfferIsForThePhonesOwnJournal() async throws {
        let suite = "garmin-glow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let words = try XCTUnwrap(self.words)
        func offer(_ pairing: StoredPairing, isConfirmed: Bool = true) async -> GarminGlowOffer? {
            let store = PairingCredentialStore(loadPairing: { pairing }, savePairing: { _ in }, deletePairing: {}, deletePushKey: {})
            return await .current(
                store: store, allowsSend: { _ in isConfirmed },
                words: { $0.id == store.snapshot().deviceOwnerID ? words : nil }, scene: .garden, defaults: defaults
            )
        }

        // It hasn't been asked what it takes.
        let first = try unwrapped(await offer(self.pairing()))
        XCTAssertEqual(first, GarminGlowOffer(glow: false, voice: false, scene: "garden", mark: first.mark, words: words))
        XCTAssertEqual(first.mark.count, 16)

        for (capabilities, glow, voice) in [
            (["glow", "glow_watch", "glow_opus"], true, true), (["glow", "glow_watch"], true, false),
            (["glow", "glow_opus"], false, false), (["glow_watch"], false, false), (["glow", "glow_watch", "glow_opus"], true, true),
        ] {
            GarminGlowSupport.save(capabilities, of: self.pairing(), to: defaults)
            let next = await offer(self.pairing())
            XCTAssertEqual(next, GarminGlowOffer(glow: glow, voice: voice, scene: "garden", mark: first.mark, words: words), "\(capabilities)")
        }

        // Paired again with it: the watch keeps what it has. With another: nothing of the first.
        let again = await offer(self.pairing(certificate: CertlessTrustFixtures.caPEM))
        XCTAssertEqual(again?.mark, first.mark)
        XCTAssertEqual(again?.voice, true)
        let other = try unwrapped(await offer(self.pairing("another")))
        XCTAssertNotEqual(other.mark, first.mark)
        XCTAssertFalse(other.mark.isEmpty || other.glow || other.voice)

        GarminGlowSupport.withdraw(from: defaults)
        let withdrawn = await offer(self.pairing())
        XCTAssertEqual(withdrawn?.glow, false)

        // A journal the owner hasn't confirmed, and one that can't be told apart.
        for unknown in [await offer(self.pairing(), isConfirmed: false), await offer(self.pairing(ca: ""))] { XCTAssertNil(unknown) }
    }

    /// The watch wakes the phone in a pocket, maybe before the keychain can be read.
    func testOnlyAPhoneThatIsSureSaysItHasNoJournal() async throws {
        let isLocked = OSAllocatedUnfairLock(initialState: true)
        let stored = OSAllocatedUnfairLock<StoredPairing?>(initialState: nil)
        let store = PairingCredentialStore(
            loadPairing: {
                if isLocked.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
                return stored.withLock { $0 }
            },
            savePairing: { _ in }, deletePairing: {}, deletePushKey: {}
        )
        let suite = "garmin-glow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        GarminGlowSupport.save(["glow", "glow_watch", "glow_opus"], of: self.pairing(), to: defaults)
        func offer(_ store: PairingCredentialStore) async -> GarminGlowOffer? {
            await .current(store: store, allowsSend: { _ in true }, words: { _ in nil }, scene: .stars, defaults: defaults)
        }
        let locked = await offer(store)
        XCTAssertNil(locked)
        isLocked.withLock { $0 = false }
        let none = await offer(store)
        XCTAssertEqual(none, .unpaired)
        let pairing = self.pairing()
        stored.withLock { $0 = pairing }
        let known = await offer(store)
        XCTAssertEqual(known?.mark, GarminGlowOffer.mark(of: pairing))
        XCTAssertEqual(known?.voice, true) // what the journal said before is still there

        // The newer place for a pairing counts as well.
        let items = GarminLockableItems()
        let keyed = PairingCredentialStore(
            loadPairing: { nil }, savePairing: { _ in }, deletePairing: {}, deletePushKey: {}, keyedSlot: KeyedPairingSlot(items: items)
        )
        let vacant = await offer(keyed)
        XCTAssertEqual(vacant, .unpaired)
        items.isLocked.withLock { $0 = true }
        let unread = await offer(keyed)
        XCTAssertNil(unread)
    }

    private func unwrapped<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }
}
