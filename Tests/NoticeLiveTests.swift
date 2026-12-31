// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import SolstoneMobile
import SolstoneSPL
import UIKit
import UserNotifications
import WebKit
import XCTest
import os
@testable import solstone_swift

nonisolated final class NoticeLiveTests: XCTestCase {
    private let idA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    private let idB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    private let idC = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    private let generation = "cccccccccccccccccccccccccccccccc"
    private let otherGeneration = "dddddddddddddddddddddddddddddddd"
    private let scopeA = "0000000000000007"
    private let scopeB = "0000000000000008"
    private var consentOn: NoticeLiveConsent { NoticeLiveConsent(ownerEnabled: true, authorization: .authorized) }

    // MARK: - Rust FFI Bridge

    func testNoticeEngineDecideMatchesAllSharedVectors() throws {
        let url = StringLiteralGrepSupport.worktreeRoot()
            .appendingPathComponent("vendor/solstone-notice-presentation/vectors/presentation.tsv")
        let text = try String(contentsOf: url, encoding: .utf8)
        let rows = text.split(whereSeparator: \.isNewline).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#") && !trimmed.hasPrefix("case ")
        }
        XCTAssertEqual(rows.count, 44)
        for row in rows {
            let col = row.split(whereSeparator: \.isWhitespace).map(String.init)
            XCTAssertEqual(col.count, 17, String(row))
            let fact = NoticeEngine.Fact(
                scopeChanged: col[1] == "1",
                sameScope: col[2] == "1",
                revision: try XCTUnwrap(NoticeEngine.Revision(rawValue: col[3])),
                arrival: try XCTUnwrap(NoticeEngine.Arrival(rawValue: col[4])),
                disposition: col[5] == "none" ? nil : try XCTUnwrap(NoticeEngine.Disposition(rawValue: col[5])),
                alert: col[6] == "1",
                read: col[7] == "1",
                explicitUnread: col[8] == "1",
                settled: col[9] == "1",
                outstanding: col[10] == "1",
                permission: col[11] == "1",
                preference: col[12] == "1",
                foreground: col[13] == "1"
            )
            let decision = NoticeEngine.decide(fact)
            XCTAssertEqual(decision.effect, try XCTUnwrap(NoticeEngine.Effect(rawValue: col[14])), col[0])
            XCTAssertEqual(decision.accept, col[15] == "1", col[0])
            XCTAssertEqual(decision.remember, col[16] == "1", col[0])
        }
    }

    func testNoticeEngineProbesParsersBackoffAndBookErrors() throws {
        let validList = Data(#"{"protocol_version":1,"generation":"\#(self.generation)","revision":5,"unread_total":2,"items":[]}"#.utf8)
        guard case .needsReady(let meta) = NoticeEngine.classifyListProbe(status: 200, body: validList) else {
            return XCTFail("expected needsReady")
        }
        XCTAssertEqual(meta.generation, self.generation)
        XCTAssertEqual(meta.revision, 5)
        XCTAssertEqual(meta.unreadTotal, 2)
        XCTAssertEqual(
            NoticeEngine.classifyReadyProbe(listMeta: meta, status: 200, body: Data(#"{"protocol_version":1}"#.utf8)),
            .ready(meta)
        )
        XCTAssertEqual(NoticeEngine.classifyListProbe(status: 200, body: nil, bodyTruncated: true), .retry)
        XCTAssertEqual(NoticeEngine.classifyListProbe(status: 404, body: nil, bodyTruncated: true), .older)
        XCTAssertEqual(NoticeEngine.classifyListProbe(status: 501, body: nil, bodyTruncated: true), .older)
        XCTAssertEqual(NoticeEngine.classifyListProbe(status: 423, body: nil, bodyTruncated: true), .locked)

        XCTAssertEqual(NoticeEngine.parseOpenPath("/app/notifications/\(self.idA)"), .notice(id: self.idA))
        XCTAssertEqual(NoticeEngine.parseOpenPath("/app/notifications/"), .historyList)
        XCTAssertEqual(NoticeEngine.parseOpenPath("/app/health"), .legacy(path: "/app/health"))
        XCTAssertEqual(NoticeEngine.parseOpenPath("/app/notifications/ready.json"), .rejected)

        XCTAssertNotNil(NoticeEngine.parseCollection(validList))
        XCTAssertNotNil(NoticeEngine.parseChanges(Data(#"{"protocol_version":1,"generation":"\#(self.generation)","revision":6,"items":[]}"#.utf8)))
        XCTAssertNotNil(NoticeEngine.parseDetail(
            Data(#"{"protocol_version":1,"generation":"\#(self.generation)","item":{"id":"\#(self.idA)","state":"event","read":false,"title":"T","body":"B"}}"#.utf8),
            expectedID: self.idA
        ))

        XCTAssertEqual(NoticeEngine.backoffMs(consecutiveErrors: 1, minMs: 1_000, maxMs: 8_000), 1_000)
        XCTAssertEqual(NoticeEngine.backoffMs(consecutiveErrors: 3, minMs: 1_000, maxMs: 8_000), 4_000)
        XCTAssertEqual(NoticeEngine.backoffMs(consecutiveErrors: 10, minMs: 1_000, maxMs: 8_000), 8_000)

        let noop = try NoticeEngine.bookStep(book: .empty(pairingScope: self.scopeA), command: .applyPairingChange(newScope: self.scopeA)).get()
        XCTAssertFalse(noop.dirty)

        // Negative twin: invalid book fails explicitly instead of silently succeeding.
        let invalidBook = NoticeEngine.NoticeBook(
            version: 1,
            pairingScope: self.scopeA,
            generation: self.generation,
            feedRevision: 0,
            entries: [
                "not-32-hex": NoticeEngine.BookEntry(
                    settled: true, outstanding: false, revision: nil, osID: nil, seenRead: false, touchedSeq: 1
                ),
            ]
        )
        if case .success = NoticeEngine.bookStep(book: invalidBook, command: .advanceCursor(revision: 1)) {
            XCTFail("expected bookStep failure for corrupt NoticeBook")
        }
    }

    // MARK: - Keychain Preservation & Legacy Blob Migration

    func testKeychainAttributesAndUpdateInPlacePreservation() throws {
        let match = NoticeLiveKeychain.matchQuery()
        XCTAssertEqual(match[kSecAttrService as String] as? String, "app.solstone.notice-live")
        XCTAssertEqual(match[kSecAttrAccount as String] as? String, "notice-references")
        XCTAssertNil(match[kSecAttrAccessGroup as String])
        XCTAssertNil(match[kSecAttrAccessible as String])
        XCTAssertEqual(match[kSecAttrSynchronizable as String] as? Bool, false)

        let add = NoticeLiveKeychain.addQuery(data: Data("x".utf8))
        XCTAssertEqual(
            add[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )

        let stored = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let failUpdates = OSAllocatedUnfairLock<Bool>(initialState: false)
        let deleteCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let seam = PushKeyStore.SecItemSeam(
            copy: { _ in
                if let data = stored.withLock({ $0 }) { return (errSecSuccess, data) }
                return (errSecItemNotFound, nil)
            },
            add: { query in
                let value = query[kSecValueData as String] as? Data
                stored.withLock { $0 = value }
                return errSecSuccess
            },
            delete: { _ in
                deleteCount.withLock { $0 += 1 }
                stored.withLock { $0 = nil }
                return errSecSuccess
            },
            update: { _, attrs in
                if failUpdates.withLock({ $0 }) { return errSecInteractionNotAllowed }
                guard stored.withLock({ $0 != nil }) else { return errSecItemNotFound }
                let value = attrs[kSecValueData as String] as? Data
                stored.withLock { $0 = value }
                return errSecSuccess
            }
        )
        let store = NoticeLiveKeychainStore(seam: seam)
        let initial = NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 3)
        XCTAssertEqual(store.save(initial), .saved)
        failUpdates.withLock { $0 = true }
        let replacement = NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 9)
        XCTAssertEqual(store.save(replacement), .failed)
        XCTAssertEqual(deleteCount.withLock { $0 }, 0)
        XCTAssertEqual(store.load(), .readable(initial))

        // PushKeyStore duplicate-add race re-reads existing 32-byte key.
        let winningKey = Data(repeating: 0x42, count: 32)
        let copies = OSAllocatedUnfairLock<Int>(initialState: 0)
        let raceStore = PushKeyStore(
            seam: PushKeyStore.SecItemSeam(
                copy: { query in
                    XCTAssertEqual(query[kSecAttrService as String] as? String, "app.solstone.push")
                    XCTAssertEqual(query[kSecAttrAccount as String] as? String, "push-key")
                    XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, "7QCG8V4M6H.app.solstone.push")
                    XCTAssertEqual(
                        query[kSecAttrAccessible as String] as? String,
                        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
                    )
                    let attempt = copies.withLock { n -> Int in n += 1; return n }
                    return attempt == 1 ? (errSecItemNotFound, nil) : (errSecSuccess, winningKey)
                },
                add: { _ in errSecDuplicateItem },
                delete: { _ in errSecSuccess }
            ),
            prefix: "7QCG8V4M6H."
        )
        XCTAssertEqual(try raceStore.loadOrCreate(), winningKey)
    }

    func testLegacy2034NoticeLiveBlobMigratesAndColdTapResolves() throws {
        let localID = "solstone.notice.11111111111111111111111111111111"
        // Raw literal JSON produced by TestFlight 2.0.34 `NoticeLiveBlob`.
        let legacyJSON = Data("""
        {
          "pairingGeneration": 7,
          "journalGeneration": "\(self.generation)",
          "feedRevision": 12,
          "references": [
            {
              "pairingGeneration": 7,
              "journalGeneration": "\(self.generation)",
              "id": "\(self.idA)",
              "feedRevision": 12,
              "settled": true,
              "wasRead": false,
              "osIdentifier": "\(localID)"
            },
            {
              "pairingGeneration": 7,
              "journalGeneration": "\(self.generation)",
              "id": "\(self.idB)",
              "feedRevision": 10,
              "settled": true,
              "wasRead": true,
              "osIdentifier": ""
            },
            {
              "pairingGeneration": 99,
              "journalGeneration": "\(self.generation)",
              "id": "\(self.idC)",
              "feedRevision": 5,
              "settled": true,
              "wasRead": false,
              "osIdentifier": "solstone.notice.22222222222222222222222222222222"
            },
            {
              "pairingGeneration": 7,
              "journalGeneration": "\(self.generation)",
              "id": "invalid-id",
              "feedRevision": 5,
              "settled": true,
              "wasRead": false,
              "osIdentifier": ""
            }
          ]
        }
        """.utf8)
        let seam = PushKeyStore.SecItemSeam(
            copy: { _ in (errSecSuccess, legacyJSON) },
            add: { _ in errSecSuccess },
            delete: { _ in errSecSuccess }
        )
        let store = NoticeLiveKeychainStore(seam: seam)
        guard case .readable(let book) = store.load() else {
            return XCTFail("expected readable migrated book")
        }
        XCTAssertEqual(book.pairingScope, self.scopeA)
        XCTAssertEqual(book.generation, self.generation)
        XCTAssertEqual(book.feedRevision, 12)
        XCTAssertEqual(book.entries.count, 2)
        XCTAssertEqual(book.entries[self.idA]?.osID, localID)
        XCTAssertEqual(book.entries[self.idB]?.seenRead, true)
        XCTAssertNil(book.entries[self.idC])

        // Migrated book passes Rust validation cleanly.
        let validated = try NoticeEngine.bookStep(book: book, command: .advanceCursor(revision: 12)).get()
        XCTAssertFalse(validated.dirty)

        // Pre-upgrade cold tap still resolves through NoticeLiveOpening.
        let opened = OSAllocatedUnfairLock<[String]>(initialState: [])
        let opening = NoticeLiveOpening(store: store, pairingScope: "", journal: "") { id in
            opened.withLock { $0.append(id) }
        }
        XCTAssertTrue(opening.retain(identifier: localID, userInfo: [:]))
        XCTAssertEqual(opened.withLock { $0 }, [self.idA])

        // Corrupt bytes recover cleanly to empty book.
        let corruptStore = NoticeLiveKeychainStore(seam: PushKeyStore.SecItemSeam(
            copy: { _ in (errSecSuccess, Data("not json".utf8)) },
            add: { _ in errSecSuccess },
            delete: { _ in errSecSuccess }
        ))
        XCTAssertEqual(corruptStore.load(), .readable(.empty()))
    }

    // MARK: - Foreground & Consent Gating, Idle Zero-Writes, Backoff

    func testForegroundAndConsentGatingWithNegativeTwins() async throws {
        // 1) Backgrounded -> 0 HTTP requests.
        let bgRig = self.makeRig()
        await bgRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: false)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(bgRig.transport.callsSnapshot().isEmpty)

        // 2) Entering background cancels an in-flight parked wait immediately without clearing banners.
        let liveRig = self.makeRig()
        liveRig.transport.enqueue(self.http(self.listJSON(revision: 1)))
        liveRig.transport.enqueue(self.http(self.readyJSON()))
        liveRig.transport.enqueue(self.http(self.snapshotJSON(revision: 1)))
        await liveRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { liveRig.transport.callsSnapshot().count >= 4 }
        let cancelsBefore = liveRig.transport.cancelCount()
        await liveRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: false)
        XCTAssertEqual(liveRig.transport.cancelCount(), cancelsBefore + 1)
        XCTAssertTrue(liveRig.poster.removedIDs().isEmpty)

        // 3) Owner opt-out / denied -> 0 HTTP requests + clears tracked AND unrecorded APNs banners offline.
        var initialBook = NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 1)
        initialBook.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 1, osID: "os-local", seenRead: false, touchedSeq: 1
        )
        let optOutRig = self.makeRig(book: initialBook)
        optOutRig.poster.seed(NoticeLiveOSItem(
            identifier: "apns-bg", verifiedNoticeID: self.idB, category: "", liveActivity: false, hasSealedEnvelope: true
        ))
        optOutRig.poster.seed(NoticeLiveOSItem(
            identifier: "SOLSTONE_SOURCES", verifiedNoticeID: nil, category: NoticeLivePresenter.sourcesCategory, liveActivity: false
        ))
        await optOutRig.loop.noteState(
            port: 9,
            pairingScope: self.scopeA,
            consent: NoticeLiveConsent(ownerEnabled: false, authorization: .authorized),
            foregroundActive: true
        )
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(optOutRig.transport.callsSnapshot().isEmpty)
        XCTAssertTrue(optOutRig.poster.removedIDs().contains("os-local"))
        XCTAssertTrue(optOutRig.poster.removedIDs().contains("apns-bg"))
        XCTAssertFalse(optOutRig.poster.removedIDs().contains("SOLSTONE_SOURCES"))

        // 3b) System permission denied twin -> 0 HTTP requests + clears tracked & unrecorded APNs banners offline.
        let deniedRig = self.makeRig(book: initialBook)
        deniedRig.poster.seed(NoticeLiveOSItem(
            identifier: "apns-denied", verifiedNoticeID: self.idB, category: "", liveActivity: false, hasSealedEnvelope: true
        ))
        deniedRig.poster.seed(NoticeLiveOSItem(
            identifier: "SOLSTONE_SOURCES", verifiedNoticeID: nil, category: NoticeLivePresenter.sourcesCategory, liveActivity: false
        ))
        await deniedRig.loop.noteState(
            port: 9,
            pairingScope: self.scopeA,
            consent: NoticeLiveConsent(ownerEnabled: true, authorization: .denied),
            foregroundActive: true
        )
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(deniedRig.transport.callsSnapshot().isEmpty)
        XCTAssertTrue(deniedRig.poster.removedIDs().contains("os-local"))
        XCTAssertTrue(deniedRig.poster.removedIDs().contains("apns-denied"))
        XCTAssertFalse(deniedRig.poster.removedIDs().contains("SOLSTONE_SOURCES"))

        // 4) Provisional + ownerEnabled + foreground polls in catch-up mode (clears read, does not interrupt).
        let provRig = self.makeRig(book: initialBook)
        provRig.poster.seed(NoticeLiveOSItem(identifier: "os-local", verifiedNoticeID: nil, category: NoticeLivePresenter.noticeCategory, liveActivity: false, isLocalNotice: true))
        provRig.transport.enqueue(self.http(self.listJSON(revision: 2)))
        provRig.transport.enqueue(self.http(self.readyJSON()))
        provRig.transport.enqueue(self.http(self.snapshotJSON(revision: 2, items: [
            ["id": self.idA, "state": "event", "read": true],
        ])))
        provRig.transport.enqueue(self.http(self.changesJSON(
            revision: 3, links: true, items: [["id": self.idB, "revision": 3, "op": "upsert", "alert": true]]
        )))
        provRig.transport.enqueue(self.http(self.detailJSON(self.idB, title: "Quiet", body: "Provisional")))
        await provRig.loop.noteState(
            port: 9,
            pairingScope: self.scopeA,
            consent: NoticeLiveConsent(ownerEnabled: true, authorization: .provisional),
            foregroundActive: true
        )
        await self.until { provRig.transport.callsSnapshot().count >= 6 }
        XCTAssertTrue(provRig.poster.removedIDs().contains("os-local"))
        XCTAssertTrue(provRig.poster.postsSnapshot().isEmpty)

        // 5) api_only (ready == false) stays quiet even when sealed_notice_links == true;
        //    sealed_notice_links == false stays quiet; sealed_notice_links == true + ready posts once.
        let apiOnlyRig = self.makeRig()
        apiOnlyRig.transport.enqueue(self.http(self.listJSON(revision: 1)))
        apiOnlyRig.transport.enqueue(NoticeLiveHTTP(status: 404, body: Data()))
        apiOnlyRig.transport.enqueue(self.http(self.snapshotJSON(revision: 1)))
        apiOnlyRig.transport.enqueue(self.http(self.changesJSON(
            revision: 2, links: true, items: [["id": self.idA, "revision": 2, "op": "upsert", "alert": true]]
        )))
        apiOnlyRig.transport.enqueue(self.http(self.detailJSON(self.idA, title: "APIOnly", body: "Body")))
        await apiOnlyRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { apiOnlyRig.transport.callsSnapshot().count >= 6 }
        XCTAssertTrue(apiOnlyRig.poster.postsSnapshot().isEmpty)

        let linksOnRig = self.makeRig()
        linksOnRig.transport.enqueue(self.http(self.listJSON(revision: 1)))
        // Transient 503 on ready.json must retry rather than permanently latching ready == false.
        linksOnRig.transport.enqueue(NoticeLiveHTTP(status: 503, body: Data()))
        linksOnRig.transport.enqueue(self.http(self.listJSON(revision: 1)))
        linksOnRig.transport.enqueue(self.http(self.readyJSON()))
        linksOnRig.transport.enqueue(self.http(self.snapshotJSON(revision: 1)))
        linksOnRig.transport.enqueue(self.http(self.changesJSON(
            revision: 2, links: false, items: [["id": self.idA, "revision": 2, "op": "upsert", "alert": true]]
        )))
        linksOnRig.transport.enqueue(self.http(self.detailJSON(self.idA, title: "FlagOff", body: "Body")))
        linksOnRig.transport.enqueue(self.http(self.changesJSON(
            revision: 3, links: true, items: [["id": self.idB, "revision": 3, "op": "upsert", "alert": true]]
        )))
        linksOnRig.transport.enqueue(self.http(self.detailJSON(self.idB, title: "FlagOn", body: "Body")))
        await linksOnRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { linksOnRig.poster.postsSnapshot().count == 1 }
        XCTAssertEqual(linksOnRig.poster.postsSnapshot().map(\.title), ["FlagOn"])

        // 6) Unreadable Keychain prevents catchUp from issuing /api/notifications?limit=50 until readable.
        let lockedTransport = ScriptedTransport()
        let lockedClock = ScriptedClock()
        let lockedStore = NoticeLiveMemoryStore(load: .unreadable)
        let lockedLoop = NoticeLiveLoop(
            transport: lockedTransport,
            poster: ScriptedPoster(),
            store: lockedStore,
            clock: lockedClock,
            consent: self.consentOn,
            foregroundActive: false,
            backoffMinMs: 10,
            backoffMaxMs: 10,
            backoffJitterPct: 0
        )
        lockedTransport.enqueue(self.http(self.listJSON(revision: 1)))
        lockedTransport.enqueue(self.http(self.readyJSON()))
        await lockedLoop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { lockedClock.sleepsSnapshot().count >= 1 }
        XCTAssertFalse(lockedTransport.callsSnapshot().contains { $0.path.contains("limit=50") })

        // 7) Older 404 journal probes once and stays latched on duplicate noteState for the same port;
        //    re-probes only after port/background change.
        let olderRig = self.makeRig()
        olderRig.transport.enqueue(NoticeLiveHTTP(status: 404, body: Data("<html>not found</html>".utf8)))
        await olderRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { await olderRig.loop.isUnsupported() }
        XCTAssertEqual(olderRig.transport.callsSnapshot().count, 1)
        await olderRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(olderRig.transport.callsSnapshot().count, 1)
        olderRig.transport.enqueue(NoticeLiveHTTP(status: 404, body: Data()))
        await olderRig.loop.noteState(port: 10, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { olderRig.transport.callsSnapshot().count == 2 }
        XCTAssertEqual(olderRig.transport.callsSnapshot().count, 2)

        // 8) Failed Keychain save during scopeB -> scopeA switch blocks catchUp from persisting
        //    scopeA's notices under stale scopeB; once saves recover, catchUp persists scopeA cleanly.
        let switchBook = NoticeEngine.NoticeBook(pairingScope: self.scopeB, generation: self.otherGeneration, feedRevision: 4)
        let switchRig = self.makeRig(book: switchBook)
        switchRig.store.setFailSaves(true)
        switchRig.transport.enqueue(self.http(self.listJSON(revision: 2)))
        switchRig.transport.enqueue(self.http(self.readyJSON()))
        await switchRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { switchRig.clock.sleepsSnapshot().count >= 1 }
        XCTAssertFalse(switchRig.transport.callsSnapshot().contains { $0.path.contains("limit=50") })
        switchRig.store.setFailSaves(false)
        switchRig.transport.enqueue(self.http(self.listJSON(revision: 2)))
        switchRig.transport.enqueue(self.http(self.readyJSON()))
        switchRig.transport.enqueue(self.http(self.snapshotJSON(revision: 2, items: [
            ["id": self.idA, "state": "event", "read": false],
        ])))
        let expectedScope = self.scopeA
        let expectedGen = self.generation
        await self.until {
            let current = await switchRig.loop.currentBook()
            return current.pairingScope == expectedScope && current.generation == expectedGen
        }
        let recoveredBook = await switchRig.loop.currentBook()
        XCTAssertEqual(recoveredBook.pairingScope, self.scopeA)
        XCTAssertEqual(recoveredBook.generation, self.generation)
        XCTAssertEqual(switchRig.store.load(), .readable(recoveredBook))

        // 9) Pairing scope switch while port == nil (or cold locked launch) updates loop.pairingScope
        //    immediately so commitSealedPresentation persists under the new scope and storeBecameReadable
        //    resets any stale book to the new scope instead of reverting to the prior scope.
        let offlineSwitchRig = self.makeRig(book: NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 1))
        await offlineSwitchRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: false)
        await offlineSwitchRig.loop.noteState(port: nil, pairingScope: self.scopeB, consent: self.consentOn, foregroundActive: true)
        let lensB = NoticeEngine.Lens(permission: true, preference: true, foregroundNoticeID: nil, historyVisible: false)
        await offlineSwitchRig.loop.commitSealedPresentation(
            id: self.idA, osIdentifier: "apns-scope-b", targetScope: self.scopeB, lens: lensB, shouldMarkPosted: true
        )
        let afterSealedB = await offlineSwitchRig.loop.currentBook()
        XCTAssertEqual(afterSealedB.pairingScope, self.scopeB)
        XCTAssertEqual(afterSealedB.entries[self.idA]?.osID, "apns-scope-b")

        let coldLockedStore = NoticeLiveMemoryStore(load: .unreadable)
        let coldLockedLoop = NoticeLiveLoop(
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            store: coldLockedStore,
            clock: ScriptedClock(),
            consent: self.consentOn,
            foregroundActive: false
        )
        await coldLockedLoop.noteState(port: nil, pairingScope: self.scopeB, consent: self.consentOn, foregroundActive: false)
        coldLockedStore.setLoad(.readable(NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 3)))
        await coldLockedLoop.storeBecameReadable()
        let unlockedBook = await coldLockedLoop.currentBook()
        XCTAssertEqual(unlockedBook.pairingScope, self.scopeB)
        XCTAssertEqual(coldLockedStore.load(), .readable(unlockedBook))

        // 10) NoticeLiveRuntime.storeBecameReadable() with stale-scope Keychain book never clobbers
        //     shadow/opening back to stale scopeA (both locked-at-init unlock and already-readable pre-noteTunnel).
        let staleLocalID = "solstone.notice.33333333333333333333333333333333"
        var staleBookA = NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 4)
        staleBookA.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 4, osID: staleLocalID, seenRead: false, touchedSeq: 1
        )
        let scopeB = self.scopeB
        let lockedUnlockStore = NoticeLiveMemoryStore(load: .unreadable)
        let lockedOpened = OSAllocatedUnfairLock<[String]>(initialState: [])
        let lockedRuntime = NoticeLiveRuntime(
            store: lockedUnlockStore,
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: scopeB, pairingGeneration: 2, fingerprint: "fp-b") },
            deliverNotice: { id, _, _ in lockedOpened.withLock { $0.append(id) } }
        )
        lockedUnlockStore.setLoad(.readable(staleBookA))
        lockedRuntime.storeBecameReadable()
        await lockedRuntime.flushUpdatesForTesting()
        let lockedResetBook = await lockedRuntime.loop.currentBook()
        XCTAssertEqual(lockedResetBook.pairingScope, scopeB)
        XCTAssertFalse(lockedRuntime.retainColdTap(identifier: staleLocalID, userInfo: [:]))
        XCTAssertTrue(lockedOpened.withLock { $0 }.isEmpty)

        // Already-readable pre-noteTunnel case (loadedToken == token): resets to scopeB; when save fails,
        // willPresent stays fail-closed via .staleScope.
        let preTunnelStore = NoticeLiveMemoryStore(load: .readable(staleBookA))
        preTunnelStore.setFailSaves(true)
        let preTunnelKey = Data(repeating: 0x66, count: 32)
        let preTunnelEnv = try self.sealOpen("/app/notifications/\(self.idA)", key: preTunnelKey)
        let preTunnelRuntime = NoticeLiveRuntime(
            store: preTunnelStore,
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { preTunnelKey },
            visibleNoticeIDProvider: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: scopeB, pairingGeneration: 2, fingerprint: "fp-b") },
            deliverNotice: { _, _, _ in }
        )
        preTunnelRuntime.noteTunnel(port: nil, pairingScope: scopeB, consent: self.consentOn, foregroundActive: true)
        preTunnelRuntime.storeBecameReadable()
        await preTunnelRuntime.flushUpdatesForTesting()
        let failClosedOpt = await preTunnelRuntime.presentationOptions(category: "", identifier: "apns-stale-pre", userInfo: ["e": preTunnelEnv])
        XCTAssertEqual(failClosedOpt, [])
        preTunnelStore.setFailSaves(false)
        preTunnelRuntime.storeBecameReadable()
        await preTunnelRuntime.flushUpdatesForTesting()
        let preTunnelReset = await preTunnelRuntime.loop.currentBook()
        XCTAssertEqual(preTunnelReset.pairingScope, scopeB)
    }

    func testIdlePollsDoZeroKeychainOrSnapshotIOAndRealChangeSaves() async {
        let rig = self.makeRig()
        rig.transport.enqueue(self.http(self.listJSON(revision: 4)))
        rig.transport.enqueue(self.http(self.readyJSON()))
        rig.transport.enqueue(self.http(self.snapshotJSON(revision: 4)))
        // Three idle 25s polls with empty items and unchanged revision.
        rig.transport.enqueue(self.http(self.changesJSON(revision: 4, links: true, items: [])))
        rig.transport.enqueue(self.http(self.changesJSON(revision: 4, links: true, items: [])))
        rig.transport.enqueue(self.http(self.changesJSON(revision: 4, links: true, items: [])))
        await rig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { rig.transport.callsSnapshot().count >= 7 }
        let savesAfterIdle = rig.store.saves.count
        let snapshotsAfterIdle = rig.poster.snapshotCallCount()
        XCTAssertEqual(savesAfterIdle, 1) // Only initial catchUp wrote Keychain; 0 writes across 3 idle polls.
        XCTAssertEqual(snapshotsAfterIdle, 1) // Only catchUp called poster.snapshot()!
        XCTAssertTrue(rig.clock.sleepsSnapshot().isEmpty)

        // Negative twin: a real revision-advancing change delivered to the parked pull DOES invoke store.save.
        rig.transport.enqueue(self.http(self.changesJSON(
            revision: 5, links: true, items: [["id": self.idA, "revision": 5, "op": "cancel", "alert": false]]
        )))
        await self.until { rig.store.saves.count > savesAfterIdle }
        XCTAssertGreaterThan(rig.store.saves.count, savesAfterIdle)
    }

    func testExponentialBackoffAndEventDrivenWake() async {
        let rig = self.makeRig(backoffMinMs: 10, backoffMaxMs: 40, backoffJitterPct: 0)
        rig.transport.enqueue(NoticeLiveHTTP(status: 503, body: Data()))
        rig.transport.enqueue(NoticeLiveHTTP(status: 503, body: Data()))
        rig.transport.enqueue(NoticeLiveHTTP(status: 503, body: Data()))
        rig.transport.enqueue(NoticeLiveHTTP(status: 503, body: Data()))
        rig.transport.enqueue(self.http(self.listJSON(revision: 1)))
        rig.transport.enqueue(self.http(self.readyJSON()))
        rig.transport.enqueue(self.http(self.snapshotJSON(revision: 1)))
        await rig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { rig.clock.sleepsSnapshot().count >= 4 }
        let sleeps = rig.clock.sleepsSnapshot().prefix(4)
        XCTAssertEqual(Array(sleeps), [.milliseconds(10), .milliseconds(20), .milliseconds(40), .milliseconds(40)])

        // After success, consecutive error count resets so next failure on the parked pull starts at minMs again.
        await self.until { rig.transport.callsSnapshot().count >= 8 }
        rig.transport.enqueue(NoticeLiveHTTP(status: 503, body: Data()))
        await self.until { rig.clock.sleepsSnapshot().count >= 5 }
        XCTAssertEqual(rig.clock.sleepsSnapshot().last, .milliseconds(10))

        // Event-driven wake: a state change cancels an in-flight long backoff sleep immediately.
        let wakeTransport = ScriptedTransport()
        let wakeClock = CancellableWakeClock()
        let wakeLoop = NoticeLiveLoop(
            transport: wakeTransport,
            poster: ScriptedPoster(),
            store: NoticeLiveMemoryStore(load: .readable(.empty(pairingScope: self.scopeA))),
            clock: wakeClock,
            consent: self.consentOn,
            foregroundActive: false,
            backoffMinMs: 60_000,
            backoffMaxMs: 60_000,
            backoffJitterPct: 0
        )
        wakeTransport.enqueue(NoticeLiveHTTP(status: 503, body: Data()))
        await wakeLoop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { wakeClock.sleepingCount() == 1 }
        await wakeLoop.noteState(port: 10, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { wakeTransport.callsSnapshot().count >= 2 }
        XCTAssertGreaterThanOrEqual(wakeTransport.callsSnapshot().count, 2)
    }

    // MARK: - Transport Reuse, Loopback Guards & Truncation

    func testPairedTransportReusesOneSessionWithLoopbackGuardsAndTruncation() async throws {
        let factoryCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let seenValidCapability = OSAllocatedUnfairLock<Bool>(initialState: false)
        let seenNoCookies = OSAllocatedUnfairLock<Bool>(initialState: false)
        let requestedEvil = OSAllocatedUnfairLock<Bool>(initialState: false)
        let requestCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let expectedCookie = LoopbackCapability.process.cookieHeaderValue
        NoticeTransportURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/evil" {
                requestedEvil.withLock { $0 = true }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .immediate(resp, Data("evil".utf8))
            }
            let idx = requestCount.withLock { n -> Int in n += 1; return n }
            if request.value(forHTTPHeaderField: "Cookie") == expectedCookie {
                seenValidCapability.withLock { $0 = true }
            }
            if !request.httpShouldHandleCookies {
                seenNoCookies.withLock { $0 = true }
            }
            switch idx {
            case 1, 5, 6:
                // True 302 redirect via URLProtocol.wasRedirectedTo (invokes URLSessionTaskDelegate).
                let evilURL = URL(string: "http://127.0.0.1:9999/evil")!
                let resp = HTTPURLResponse(
                    url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                    headerFields: ["Location": evilURL.absoluteString]
                )!
                return .redirect(resp, URLRequest(url: evilURL))
            case 2:
                // >64 KiB body must return truncated == true with status 200.
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .immediate(resp, Data(repeating: 0x61, count: 70_000))
            case 3:
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .immediate(resp, Data(#"{"ok":true}"#.utf8))
            default:
                // Stalled stream after response headers must cancel cleanly on task timeout.
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .stallAfterHeaders(resp)
            }
        }
        defer { NoticeTransportURLProtocol.handler = nil }

        // Default loopback session carries empty proxy dict and JournalVersionRedirectDelegate.
        let defaultSession = AuthenticatedHomeClient.makeReusableLoopbackSession()
        defer { defaultSession.invalidateAndCancel() }
        XCTAssertEqual((defaultSession.configuration.connectionProxyDictionary as? [String: Any])?.isEmpty, true)
        XCTAssertTrue(defaultSession.delegate is JournalVersionRedirectDelegate)

        let transport = NoticeLivePairedTransport(sessionFactory: {
            factoryCount.withLock { $0 += 1 }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [NoticeTransportURLProtocol.self]
            config.connectionProxyDictionary = [:]
            return URLSession(configuration: config, delegate: defaultSession.delegate, delegateQueue: nil)
        })
        transport.setPort(8474)

        let first = try await transport.get(path: "/api/notifications?limit=1", timeout: .seconds(5), maxBytes: 65_536)
        XCTAssertEqual(first.status, 302)
        XCTAssertFalse(requestedEvil.withLock { $0 })
        let second = try await transport.get(path: "/api/notifications?limit=1", timeout: .seconds(5), maxBytes: 65_536)
        XCTAssertEqual(second.status, 200)
        XCTAssertTrue(second.bodyTruncated)
        XCTAssertNil(second.body)
        let third = try await transport.get(path: "/api/notifications?limit=1", timeout: .seconds(5), maxBytes: 65_536)
        XCTAssertEqual(third.status, 200)
        XCTAssertFalse(third.bodyTruncated)

        let start = ContinuousClock.now
        do {
            _ = try await transport.get(path: "/api/notifications/changes", timeout: .milliseconds(150), maxBytes: 524_288)
            XCTFail("expected stalled stream to time out")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(2))

        // A session that would follow doesn't get to: the request brings its own refusal.
        let permissiveConfig = URLSessionConfiguration.ephemeral
        permissiveConfig.protocolClasses = [NoticeTransportURLProtocol.self]
        let permissiveSession = URLSession(configuration: permissiveConfig, delegate: nil, delegateQueue: nil)
        defer { permissiveSession.invalidateAndCancel() }
        let refused = try await AuthenticatedHomeClient.cappedLoopbackGET(
            in: permissiveSession, localPort: 8474, path: "/api/notifications?limit=1", timeout: .seconds(5), maxBytes: 65_536
        )
        XCTAssertEqual(refused.status, 302)
        XCTAssertFalse(requestedEvil.withLock { $0 })
        // Negative twin: the same session, asked directly, goes to /evil.
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8474/api/notifications?limit=1"))
        let (_, followed) = try await permissiveSession.data(from: url)
        XCTAssertEqual((followed as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(requestedEvil.withLock { $0 })

        XCTAssertEqual(factoryCount.withLock { $0 }, 1)
        XCTAssertTrue(seenValidCapability.withLock { $0 })
        XCTAssertTrue(seenNoCookies.withLock { $0 })
    }

    // MARK: - O(1) Keychain Read, O(N) Reconcile, Delayed APNs & Cursor Hold

    func testPosterLoadsKeyOncePerSnapshotAndReconcileClearsDelayedAndDuplicateAPNs() async throws {
        let key = Data(repeating: 0x33, count: 32)
        let keyLoads = OSAllocatedUnfairLock<Int>(initialState: 0)
        var requests: [UNNotificationRequest] = []
        for idx in 0..<6 {
            let content = UNMutableNotificationContent()
            content.userInfo = ["e": try self.sealOpen("/app/notifications/\(self.idA)", key: key)]
            requests.append(UNNotificationRequest(identifier: "apns-\(idx)", content: content, trigger: nil))
        }
        let items = NoticeLiveCenterPoster.items(from: requests) {
            keyLoads.withLock { $0 += 1 }
            return key
        }
        XCTAssertEqual(keyLoads.withLock { $0 }, 1)
        XCTAssertEqual(items.count, 6)
        XCTAssertTrue(items.allSatisfy { $0.verifiedNoticeID == self.idA && $0.hasSealedEnvelope })

        // Zero key loads when no request carries an envelope.
        let localOnly = [UNNotificationRequest(
            identifier: "solstone.notice.\(self.idA)",
            content: UNMutableNotificationContent(),
            trigger: nil
        )]
        _ = NoticeLiveCenterPoster.items(from: localOnly) {
            keyLoads.withLock { $0 += 1 }
            return key
        }
        XCTAssertEqual(keyLoads.withLock { $0 }, 1)

        // Reconcile: swiped-away banner clears outstanding; delayed off-page APNs at same revision
        // and duplicate local+APNs banners both clear; 404 detail clears via apply_missing;
        // single poster.snapshot() per catchUp pass.
        var book = NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 5)
        book.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 4, osID: "os-swiped", seenRead: false, touchedSeq: 1
        )
        book.entries[self.idB] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 4, osID: "os-local-b", seenRead: false, touchedSeq: 2
        )
        book.entries[self.idC] = NoticeEngine.BookEntry(
            settled: true, outstanding: false, revision: 5, osID: nil, seenRead: false, touchedSeq: 3
        )
        let rig = self.makeRig(book: book)
        // os-swiped is absent (swiped away); idB has BOTH local and duplicate APNs; idC has delayed off-page APNs at revision == page.revision (5).
        rig.poster.seed(NoticeLiveOSItem(identifier: "os-local-b", verifiedNoticeID: nil, category: NoticeLivePresenter.noticeCategory, liveActivity: false, isLocalNotice: true))
        rig.poster.seed(NoticeLiveOSItem(identifier: "apns-dup-b", verifiedNoticeID: self.idB, category: "", liveActivity: false, hasSealedEnvelope: true))
        rig.poster.seed(NoticeLiveOSItem(identifier: "apns-delayed-c", verifiedNoticeID: self.idC, category: "", liveActivity: false, hasSealedEnvelope: true))

        rig.transport.enqueue(self.http(self.listJSON(revision: 5)))
        rig.transport.enqueue(self.http(self.readyJSON()))
        rig.transport.enqueue(self.http(self.snapshotJSON(revision: 5, items: [
            ["id": self.idB, "state": "event", "read": true],
        ])))
        // Off-page check for idC returns 404 (apply_missing). idA was swiped away so NO detail GET for idA!
        rig.transport.enqueue(NoticeLiveHTTP(status: 404, body: Data()))

        await rig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { rig.transport.callsSnapshot().count >= 5 }
        XCTAssertEqual(rig.poster.snapshotCallCount(), 1)
        XCTAssertTrue(rig.poster.removedIDs().contains("os-local-b"))
        XCTAssertTrue(rig.poster.removedIDs().contains("apns-dup-b"))
        XCTAssertTrue(rig.poster.removedIDs().contains("apns-delayed-c"))
        XCTAssertFalse(rig.transport.callsSnapshot().contains { $0.path.contains(self.idA) })
        let updated = await rig.loop.currentBook()
        XCTAssertEqual(updated.entries[self.idA]?.outstanding, false)
    }

    func testTransientDetailAndTruncationFailuresHoldCursor() async {
        // 503 detail failure holds feed_revision at 1.
        let rig = self.makeRig()
        rig.transport.enqueue(self.http(self.listJSON(revision: 1)))
        rig.transport.enqueue(self.http(self.readyJSON()))
        rig.transport.enqueue(self.http(self.snapshotJSON(revision: 1)))
        rig.transport.enqueue(self.http(self.changesJSON(
            revision: 2, links: true, items: [["id": self.idA, "revision": 2, "op": "upsert", "alert": true]]
        )))
        rig.transport.enqueue(NoticeLiveHTTP(status: 503, body: Data()))
        await rig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { rig.clock.sleepsSnapshot().count >= 1 }
        let rev = await rig.loop.feedRevision()
        XCTAssertEqual(rev, 1)

        // >512 KiB truncated changes and detail payloads also hold feed_revision without advancing.
        let truncRig = self.makeRig()
        truncRig.transport.enqueue(self.http(self.listJSON(revision: 1)))
        truncRig.transport.enqueue(self.http(self.readyJSON()))
        truncRig.transport.enqueue(self.http(self.snapshotJSON(revision: 1)))
        truncRig.transport.enqueue(NoticeLiveHTTP(status: 200, body: nil, bodyTruncated: true))
        truncRig.transport.enqueue(self.http(self.changesJSON(
            revision: 2, links: true, items: [["id": self.idA, "revision": 2, "op": "upsert", "alert": true]]
        )))
        truncRig.transport.enqueue(NoticeLiveHTTP(status: 200, body: nil, bodyTruncated: true))
        await truncRig.loop.noteState(port: 9, pairingScope: self.scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { truncRig.clock.sleepsSnapshot().count >= 2 }
        let truncRev = await truncRig.loop.feedRevision()
        XCTAssertEqual(truncRev, 1)
    }

    // MARK: - Fast willPresent, Provisional .list, Local .sound & Unpair

    func testFastWillPresentProvisionalListSuppressionAndLocalSound() async throws {
        // Local presenter content carries default sound.
        let content = NoticeLivePresenter.content(identifier: "solstone.notice.\(self.idA)", title: "Hi", body: "Body")
        XCTAssertEqual(content.sound, .default)

        let key = Data(repeating: 0x55, count: 32)
        let envelopeA = try self.sealOpen("/app/notifications/\(self.idA)", key: key)
        let envelopeB = try self.sealOpen("/app/notifications/\(self.idB)", key: key)
        let scopeA = self.scopeA
        let idB = self.idB
        let visibleID = OSAllocatedUnfairLock<String?>(initialState: nil)
        let poster = ScriptedPoster()
        let store = NoticeLiveMemoryStore(load: .readable(.empty(pairingScope: scopeA)))
        let runtime = NoticeLiveRuntime(
            store: store,
            transport: ScriptedTransport(),
            poster: poster,
            clock: ScriptedClock(),
            key: { key },
            visibleNoticeIDProvider: { visibleID.withLock { $0 } },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: scopeA, pairingGeneration: 1, fingerprint: "fp-a") },
            deliverNotice: { _, _, _ in }
        )

        // Authorized + ownerEnabled -> [.banner, .list, .sound], zero poster.snapshot calls.
        runtime.noteTunnel(port: nil, pairingScope: scopeA, consent: self.consentOn, foregroundActive: true)
        let first = await runtime.presentationOptions(category: "", identifier: "apns-1", userInfo: ["e": envelopeA])
        XCTAssertEqual(first, [.banner, .list, .sound])
        XCTAssertEqual(poster.snapshotCallCount(), 0)

        // Repeat sealed push for already-settled notice -> [].
        let repeatOpt = await runtime.presentationOptions(category: "", identifier: "apns-1b", userInfo: ["e": envelopeA])
        XCTAssertEqual(repeatOpt, [])

        // Confirmed visible matching notice -> suppressed ([]). Navigating away does NOT re-alert idB
        // even if a concurrent book sync occurs before commitSealed drains, while a fresh notice rings.
        visibleID.withLock { $0 = idB }
        let suppressed = await runtime.presentationOptions(category: "", identifier: "apns-2", userInfo: ["e": envelopeB])
        XCTAssertEqual(suppressed, [])
        // Force a concurrent shadow book sync from the pre-inline store before commitSealed drains.
        runtime.storeBecameReadable()
        visibleID.withLock { $0 = nil }
        let repeatSuppressed = await runtime.presentationOptions(category: "", identifier: "apns-2-dup", userInfo: ["e": envelopeB])
        XCTAssertEqual(repeatSuppressed, [])
        let freshID = "22222222222222222222222222222222"
        let freshEnv = try self.sealOpen("/app/notifications/\(freshID)", key: key)
        let restored = await runtime.presentationOptions(category: "", identifier: "apns-2b", userInfo: ["e": freshEnv])
        XCTAssertEqual(restored, [.banner, .list, .sound])

        // Provisional + ownerEnabled preserves .list (quiet delivery, no banner/sound).
        let provEnvelope = try self.sealOpen("/app/notifications/\(self.idC)", key: key)
        runtime.noteTunnel(
            port: nil,
            pairingScope: scopeA,
            consent: NoticeLiveConsent(ownerEnabled: true, authorization: .provisional),
            foregroundActive: true
        )
        let provisional = await runtime.presentationOptions(category: "", identifier: "apns-3", userInfo: ["e": provEnvelope])
        XCTAssertEqual(provisional, [.list])

        // Mismatched book pairingScope (e.g. pairing changed before Keychain book could reset) returns [].
        let mismatchStore = NoticeLiveMemoryStore(load: .readable(.empty(pairingScope: self.scopeB)))
        mismatchStore.setFailSaves(true)
        let mismatchRuntime = NoticeLiveRuntime(
            store: mismatchStore,
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { key },
            visibleNoticeIDProvider: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: scopeA, pairingGeneration: 1, fingerprint: "fp-a") },
            deliverNotice: { _, _, _ in }
        )
        mismatchRuntime.noteTunnel(port: nil, pairingScope: scopeA, consent: self.consentOn, foregroundActive: true)
        await mismatchRuntime.flushUpdatesForTesting()
        let mismatched = await mismatchRuntime.presentationOptions(category: "", identifier: "apns-mis", userInfo: ["e": envelopeA])
        XCTAssertEqual(mismatched, [])

        // Negative twins: ownerEnabled == false, authorization == .denied, and post-unpair nil key all return [].
        let env4 = try self.sealOpen("/app/notifications/11111111111111111111111111111111", key: key)
        runtime.noteTunnel(
            port: nil,
            pairingScope: scopeA,
            consent: NoticeLiveConsent(ownerEnabled: false, authorization: .authorized),
            foregroundActive: true
        )
        let ownerOff = await runtime.presentationOptions(category: "", identifier: "apns-4", userInfo: ["e": env4])
        XCTAssertEqual(ownerOff, [])

        runtime.noteTunnel(
            port: nil,
            pairingScope: scopeA,
            consent: NoticeLiveConsent(ownerEnabled: true, authorization: .denied),
            foregroundActive: true
        )
        let denied = await runtime.presentationOptions(category: "", identifier: "apns-5", userInfo: ["e": env4])
        XCTAssertEqual(denied, [])
        XCTAssertEqual(poster.snapshotCallCount(), 0)

        // Post-forgetJournal with deleted key (key() == nil) stays silent (returns [], never rings).
        let unpairKeyLoads = OSAllocatedUnfairLock<Int>(initialState: 0)
        let postUnpairRuntime = NoticeLiveRuntime(
            store: NoticeLiveMemoryStore(load: .readable(.empty(pairingScope: scopeA))),
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { unpairKeyLoads.withLock { $0 += 1 }; return nil },
            visibleNoticeIDProvider: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: "", pairingGeneration: 0, fingerprint: nil) },
            deliverNotice: { _, _, _ in }
        )
        postUnpairRuntime.forgetJournal()
        let postUnpair = await postUnpairRuntime.presentationOptions(category: "", identifier: "apns-unpaired", userInfo: ["e": env4])
        XCTAssertEqual(postUnpair, [])
        XCTAssertEqual(unpairKeyLoads.withLock { $0 }, 0)

        // FIFO serialization: forgetJournal() followed immediately by noteTunnel(scopeB) keeps scopeB intact.
        postUnpairRuntime.noteTunnel(port: nil, pairingScope: self.scopeB, consent: self.consentOn, foregroundActive: true)
        await postUnpairRuntime.flushUpdatesForTesting()
        let finalBook = await postUnpairRuntime.loop.currentBook()
        XCTAssertEqual(finalBook.pairingScope, self.scopeB)

        // TOCTOU race: forgetJournal() / opt-out executing during willPresent await suspension still returns [].
        let toctouBox = OSAllocatedUnfairLock<NoticeLiveRuntime?>(initialState: nil)
        let toctouForget = NoticeLiveRuntime(
            store: NoticeLiveMemoryStore(load: .readable(.empty(pairingScope: scopeA))),
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { key },
            visibleNoticeIDProvider: {
                toctouBox.withLock { $0 }?.forgetJournal()
                return nil
            },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: scopeA, pairingGeneration: 1, fingerprint: "fp-a") },
            deliverNotice: { _, _, _ in }
        )
        toctouBox.withLock { $0 = toctouForget }
        toctouForget.noteTunnel(port: nil, pairingScope: scopeA, consent: self.consentOn, foregroundActive: true)
        let racedForget = await toctouForget.presentationOptions(category: "", identifier: "apns-race-forget", userInfo: ["e": env4])
        XCTAssertEqual(racedForget, [])

        let toctouOptOutBox = OSAllocatedUnfairLock<NoticeLiveRuntime?>(initialState: nil)
        let toctouOptOut = NoticeLiveRuntime(
            store: NoticeLiveMemoryStore(load: .readable(.empty(pairingScope: scopeA))),
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { key },
            visibleNoticeIDProvider: {
                toctouOptOutBox.withLock { $0 }?.noteTunnel(
                    port: nil,
                    pairingScope: scopeA,
                    consent: NoticeLiveConsent(ownerEnabled: false, authorization: .authorized),
                    foregroundActive: true
                )
                return nil
            },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: scopeA, pairingGeneration: 1, fingerprint: "fp-a") },
            deliverNotice: { _, _, _ in }
        )
        toctouOptOutBox.withLock { $0 = toctouOptOut }
        toctouOptOut.noteTunnel(port: nil, pairingScope: scopeA, consent: self.consentOn, foregroundActive: true)
        let racedOptOut = await toctouOptOut.presentationOptions(category: "", identifier: "apns-race-off", userInfo: ["e": env4])
        XCTAssertEqual(racedOptOut, [])

        // Race: pull/catchUp adopts newly-shown APNs banner via markPosted before commitSealedPresentation drains ->
        // must keep live banner (not remove it), while an already-seenRead notice DOES remove the stale banner.
        var adoptedBook = NoticeEngine.NoticeBook(pairingScope: scopeA, generation: self.generation, feedRevision: 2)
        adoptedBook.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: nil, osID: "apns-live", seenRead: false, touchedSeq: 1
        )
        adoptedBook.entries[self.idB] = NoticeEngine.BookEntry(
            settled: true, outstanding: false, revision: 2, osID: nil, seenRead: true, touchedSeq: 2
        )
        let raceRig = self.makeRig(book: adoptedBook)
        let activeLens = NoticeEngine.Lens(permission: true, preference: true, foregroundNoticeID: nil, historyVisible: false)
        await raceRig.loop.commitSealedPresentation(
            id: self.idA, osIdentifier: "apns-live", targetScope: scopeA, lens: activeLens, shouldMarkPosted: true
        )
        XCTAssertFalse(raceRig.poster.removedIDs().contains("apns-live"))
        let afterAdopted = await raceRig.loop.currentBook()
        XCTAssertEqual(afterAdopted.entries[self.idA]?.osID, "apns-live")

        await raceRig.loop.commitSealedPresentation(
            id: self.idB, osIdentifier: "apns-stale-read", targetScope: scopeA, lens: activeLens, shouldMarkPosted: true
        )
        XCTAssertTrue(raceRig.poster.removedIDs().contains("apns-stale-read"))
        let afterRead = await raceRig.loop.currentBook()
        XCTAssertEqual(afterRead.entries[self.idB]?.outstanding, false)
    }

    func testLiveAndSealedCrossChannelDeduplicationInBothArrivalOrders() async throws {
        let key = Data(repeating: 0x44, count: 32)
        let envelopeA = try self.sealOpen("/app/notifications/\(self.idA)", key: key)
        let envelopeB = try self.sealOpen("/app/notifications/\(self.idB)", key: key)
        let scopeA = self.scopeA
        let transport = ScriptedTransport()
        let poster = ScriptedPoster()
        let store = NoticeLiveMemoryStore(load: .readable(.empty(pairingScope: scopeA)))
        let runtime = NoticeLiveRuntime(
            store: store,
            transport: transport,
            poster: poster,
            clock: ScriptedClock(),
            key: { key },
            visibleNoticeIDProvider: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: scopeA, pairingGeneration: 1, fingerprint: "fp-a") },
            deliverNotice: { _, _, _ in }
        )

        // Order 1 (live -> sealed): live changes upsert posts once and suppresses subsequent sealed push.
        transport.enqueue(self.http(self.listJSON(revision: 1)))
        transport.enqueue(self.http(self.readyJSON()))
        transport.enqueue(self.http(self.snapshotJSON(revision: 1)))
        transport.enqueue(self.http(self.changesJSON(
            revision: 2, links: true, items: [["id": self.idA, "revision": 2, "op": "upsert", "alert": true]]
        )))
        transport.enqueue(self.http(self.detailJSON(self.idA, title: "Live First", body: "Body")))
        runtime.noteTunnel(port: 9, pairingScope: scopeA, consent: self.consentOn, foregroundActive: true)
        await self.until { poster.postsSnapshot().count == 1 && transport.callsSnapshot().count >= 6 }
        XCTAssertEqual(poster.postsSnapshot().map(\.title), ["Live First"])

        let sealedAfterLive = await runtime.presentationOptions(
            category: "", identifier: "apns-after-live", userInfo: ["e": envelopeA]
        )
        XCTAssertEqual(sealedAfterLive, [])

        // Order 2 (sealed -> live): willPresent settles idB in shadow state immediately and suppresses
        // a concurrent live changes upsert for idB via isConcurrentlySettled without double-posting.
        let sealedFirst = await runtime.presentationOptions(
            category: "", identifier: "apns-before-live", userInfo: ["e": envelopeB]
        )
        XCTAssertEqual(sealedFirst, [.banner, .list, .sound])

        transport.enqueue(self.http(self.changesJSON(
            revision: 3, links: true, items: [["id": self.idB, "revision": 3, "op": "upsert", "alert": true]]
        )))
        transport.enqueue(self.http(self.detailJSON(self.idB, title: "Live Second", body: "Body")))
        await self.until { transport.callsSnapshot().count >= 8 }
        XCTAssertEqual(poster.postsSnapshot().count, 1)
    }

    @MainActor
    func testForgetJournalClearsAPNsBannersEvenAfterPushKeyDeletion() async throws {
        let key = Data(repeating: 0x77, count: 32)
        let sealedEnvelope = try self.sealOpen("/app/notifications/\(self.idB)", key: key)
        let localID = "solstone.notice.11111111111111111111111111111111"

        // Drive real NoticeLiveCenterPoster.items(from:loadKey:) with key == nil (post PushKeyStore.delete()).
        let localContent = UNMutableNotificationContent()
        localContent.categoryIdentifier = NoticeLivePresenter.noticeCategory
        let apnsContent = UNMutableNotificationContent()
        apnsContent.userInfo = ["e": sealedEnvelope]
        let sourcesContent = UNMutableNotificationContent()
        sourcesContent.categoryIdentifier = NoticeLivePresenter.sourcesCategory
        let observerContent = UNMutableNotificationContent()
        observerContent.categoryIdentifier = NoticeLivePresenter.observerCategory
        let screencastContent = UNMutableNotificationContent()
        screencastContent.categoryIdentifier = ScreencastUnconfirmedAlertNotification.categoryIdentifier
        screencastContent.userInfo = ["e": sealedEnvelope]
        let keyLoadsForScreencast = OSAllocatedUnfairLock<Int>(initialState: 0)
        let screencastOnly = NoticeLiveCenterPoster.items(from: [
            UNNotificationRequest(
                identifier: ScreencastUnconfirmedAlertNotification.identifier,
                content: screencastContent,
                trigger: nil
            ),
        ], loadKey: {
            keyLoadsForScreencast.withLock { $0 += 1 }
            return key
        })
        XCTAssertEqual(keyLoadsForScreencast.withLock { $0 }, 0)
        XCTAssertEqual(screencastOnly.count, 1)
        XCTAssertFalse(screencastOnly[0].isRemovableNoticeBanner)
        XCTAssertNil(screencastOnly[0].verifiedNoticeID)

        let mappedItems = NoticeLiveCenterPoster.items(from: [
            UNNotificationRequest(identifier: localID, content: localContent, trigger: nil),
            UNNotificationRequest(identifier: "apns-unrecorded", content: apnsContent, trigger: nil),
            UNNotificationRequest(identifier: "sources-keep", content: sourcesContent, trigger: nil),
            UNNotificationRequest(identifier: "observer-keep", content: observerContent, trigger: nil),
            UNNotificationRequest(
                identifier: ScreencastUnconfirmedAlertNotification.identifier,
                content: screencastContent,
                trigger: nil
            ),
        ], loadKey: { nil })
        let apnsItem = try XCTUnwrap(mappedItems.first { $0.identifier == "apns-unrecorded" })
        XCTAssertTrue(apnsItem.hasSealedEnvelope)
        XCTAssertNil(apnsItem.verifiedNoticeID)
        XCTAssertTrue(apnsItem.isRemovableNoticeBanner)
        let screencastItem = try XCTUnwrap(mappedItems.first { $0.identifier == ScreencastUnconfirmedAlertNotification.identifier })
        XCTAssertFalse(screencastItem.isRemovableNoticeBanner)

        var book = NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 3)
        book.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 3, osID: localID, seenRead: false, touchedSeq: 1
        )
        // 1) Locked during forgetJournal -> store unlocks later -> storeBecameReadable flushes empty book
        //    instead of resurrecting stale pairingScope/cold-tap entries.
        let store = NoticeLiveMemoryStore(load: .unreadable)
        let poster = ScriptedPoster()
        for item in mappedItems { poster.seed(item) }
        let delivered = OSAllocatedUnfairLock<[String]>(initialState: [])

        let runtime = NoticeLiveRuntime(
            store: store,
            transport: ScriptedTransport(),
            poster: poster,
            clock: ScriptedClock(),
            key: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: "", pairingGeneration: 0, fingerprint: nil) },
            deliverNotice: { id, _, _ in delivered.withLock { $0.append(id) } }
        )
        XCTAssertTrue(runtime.retainColdTap(identifier: localID, userInfo: [:]))

        let suiteName = "notice.forget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let manager = PushNotificationManager(
            journalSendAllowed: { false },
            registrationOwner: { nil },
            defaults: defaults,
            session: .shared,
            keyStore: .memory(),
            retryDelays: [],
            sleep: { _ in },
            register: {},
            isSimulator: true,
            profileBytes: { nil },
            noticeLive: runtime
        )
        manager.setOwnerEnabledForTesting(true)
        // Store is STILL unreadable when forgetJournal() runs.
        manager.forgetJournal()
        await runtime.flushUpdatesForTesting()

        // Device unlocks later while still unpaired: stale persisted book must be overwritten with .empty().
        store.setLoad(.readable(book))
        runtime.storeBecameReadable()
        await runtime.flushUpdatesForTesting()

        XCTAssertTrue(poster.removedIDs().contains(localID))
        XCTAssertTrue(poster.removedIDs().contains("apns-unrecorded"))
        XCTAssertFalse(poster.removedIDs().contains("sources-keep"))
        XCTAssertFalse(poster.removedIDs().contains("observer-keep"))
        XCTAssertFalse(poster.removedIDs().contains(ScreencastUnconfirmedAlertNotification.identifier))
        XCTAssertTrue(delivered.withLock { $0 }.isEmpty)
        XCTAssertEqual(store.load(), .readable(.empty()))
        let resetBook = await runtime.loop.currentBook()
        XCTAssertEqual(resetBook, .empty())

        // 2) Unlocked before forgetJournal without any prior noteState also wipes persisted book immediately.
        let unlockedStore = NoticeLiveMemoryStore(load: .unreadable)
        let unlockedRuntime = NoticeLiveRuntime(
            store: unlockedStore,
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: "", pairingGeneration: 0, fingerprint: nil) },
            deliverNotice: { _, _, _ in }
        )
        unlockedStore.setLoad(.readable(book))
        unlockedRuntime.forgetJournal()
        await unlockedRuntime.flushUpdatesForTesting()
        XCTAssertEqual(unlockedStore.load(), .readable(.empty()))
        let clearedUnlocked = await unlockedRuntime.loop.currentBook()
        XCTAssertEqual(clearedUnlocked, .empty())

        // 3) In-flight loop scope publish racing against forgetJournal() must NOT resurrect stale scope/generation.
        let raceStore = NoticeLiveMemoryStore(load: .readable(book))
        let raceRuntime = NoticeLiveRuntime(
            store: raceStore,
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: "", pairingGeneration: 0, fingerprint: nil) },
            deliverNotice: { _, _, _ in }
        )
        raceRuntime.forgetJournal()
        // Simulate an in-flight loop callback firing storeBecameReadable/adoptBook BEFORE drainStateUpdates finishes forgetJournal.
        await raceRuntime.loop.storeBecameReadable()
        await raceRuntime.flushUpdatesForTesting()
        XCTAssertEqual(raceStore.load(), .readable(.empty()))
        let postRaceBook = await raceRuntime.loop.currentBook()
        XCTAssertEqual(postRaceBook, .empty())
        let postRaceOpt = await raceRuntime.presentationOptions(category: "", identifier: "apns-post-race", userInfo: ["e": sealedEnvelope])
        XCTAssertEqual(postRaceOpt, [])
    }

    func testScreencastUnconfirmedPresentationOptionsStayQuietWhenAuthorized() async {
        let scope = self.scopeA
        let runtime = NoticeLiveRuntime(
            store: NoticeLiveMemoryStore(load: .readable(.empty(pairingScope: scope))),
            transport: ScriptedTransport(),
            poster: ScriptedPoster(),
            clock: ScriptedClock(),
            key: { nil },
            pairingProvider: { NoticeLiveRuntime.PairingSnapshot(scope: scope, pairingGeneration: 1, fingerprint: nil) },
            deliverNotice: { _, _, _ in }
        )
        runtime.noteTunnel(
            port: nil,
            pairingScope: scope,
            consent: self.consentOn,
            foregroundActive: true
        )
        await runtime.flushUpdatesForTesting()

        // Controls on the same authorized foreground runtime return bannerOptions.
        let observerOptions = await runtime.presentationOptions(
            category: NoticeLivePresenter.observerCategory,
            identifier: "observer-keep",
            userInfo: [:]
        )
        XCTAssertEqual(observerOptions, NoticeLivePresenter.bannerOptions)
        let uncategorizedOptions = await runtime.presentationOptions(
            category: "UNRELATED_CATEGORY",
            identifier: "unrelated-1",
            userInfo: [:]
        )
        XCTAssertEqual(uncategorizedOptions, NoticeLivePresenter.bannerOptions)

        // Unconfirmed screencast alerts stay quiet in foreground even when ownerEnabled=true and authorized.
        let screencastOptions = await runtime.presentationOptions(
            category: ScreencastUnconfirmedAlertNotification.categoryIdentifier,
            identifier: ScreencastUnconfirmedAlertNotification.identifier,
            userInfo: [:]
        )
        XCTAssertEqual(screencastOptions, NoticeLivePresenter.quietOptions)
    }

    @MainActor
    func testImmediateRepeatLiveTapKeepsIntentButAHeldTapRetiresIt() throws {
        let localID = "solstone.notice.33333333333333333333333333333333"
        let scope = self.scopeA
        var book = NoticeEngine.NoticeBook(pairingScope: scope, generation: self.generation, feedRevision: 3)
        book.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 3, osID: localID, seenRead: false, touchedSeq: 1
        )
        let store = NoticeLiveMemoryStore(load: .readable(book))
        let routes = PendingNotificationRouteState()
        let runtime = NoticeLiveRuntime(
            store: store, transport: ScriptedTransport(), poster: ScriptedPoster(), clock: ScriptedClock(),
            key: { nil },
            pairingProvider: { .init(scope: scope, pairingGeneration: 1, fingerprint: "a") },
            deliverNotice: { id, generation, fingerprint in
                let tap = NoticeIntake(fingerprint: id, open: .notice(id: id), heldEnvelope: nil)
                routes.accept(tap, pairingGeneration: generation, fingerprint: fingerprint)
            }
        )
        routes.acceptLiveTap(identifier: localID, runtime: runtime)
        let intent = try XCTUnwrap(routes.notice?.intent)
        let serial = routes.presentSerial
        routes.acceptLiveTap(identifier: localID, runtime: runtime)
        XCTAssertEqual(routes.notice?.intent, intent)
        XCTAssertEqual(routes.presentSerial, serial + 1)
        store.setLoad(.unreadable)
        routes.acceptLiveTap(identifier: localID, runtime: runtime)
        XCTAssertNil(routes.notice)
        store.setLoad(.readable(book))
        runtime.storeBecameReadable()
        XCTAssertEqual(routes.notice?.open, .notice(id: self.idA))
    }

    @MainActor
    func testNewDestinationRetiresLiveTapBeforeAndAfterResolution() {
        let localID = "solstone.notice.33333333333333333333333333333333"
        let scope = self.scopeA
        var book = NoticeEngine.NoticeBook(pairingScope: scope, generation: self.generation, feedRevision: 3)
        book.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 3, osID: localID, seenRead: false, touchedSeq: 1
        )
        let store = NoticeLiveMemoryStore(load: .unreadable)
        let delivered = OSAllocatedUnfairLock<[String]>(initialState: [])
        let paired = OSAllocatedUnfairLock(initialState: false)
        let runtime = NoticeLiveRuntime(
            store: store, transport: ScriptedTransport(), poster: ScriptedPoster(), clock: ScriptedClock(),
            key: { nil },
            pairingProvider: {
                NoticeLiveRuntime.PairingSnapshot(scope: scope, pairingGeneration: 1,
                    fingerprint: paired.withLock { $0 } ? "a" : nil)
            },
            deliverNotice: { id, _, _ in delivered.withLock { $0.append(id) } }
        )
        XCTAssertTrue(runtime.retainColdTap(identifier: localID, userInfo: [:]))
        runtime.discardPendingTap()
        store.setLoad(.readable(book))
        runtime.storeBecameReadable()
        paired.withLock { $0 = true }
        runtime.storeBecameReadable()
        XCTAssertTrue(delivered.withLock { $0 }.isEmpty)
        paired.withLock { $0 = false }
        XCTAssertTrue(runtime.retainColdTap(identifier: localID, userInfo: [:]))
        runtime.discardPendingTap()
        paired.withLock { $0 = true }
        runtime.storeBecameReadable()
        XCTAssertTrue(delivered.withLock { $0 }.isEmpty)
        XCTAssertTrue(runtime.retainColdTap(identifier: localID, userInfo: [:]))
        XCTAssertEqual(delivered.withLock { $0 }, [self.idA])
    }

    func testNoticeLiveTapResolveRejectsForgedPayloadAndStaleScopes() {
        let localID = "solstone.notice.11111111111111111111111111111111"
        var book = NoticeEngine.NoticeBook(pairingScope: self.scopeA, generation: self.generation, feedRevision: 2)
        book.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 2, osID: localID, seenRead: false, touchedSeq: 1
        )
        let forged: [AnyHashable: Any] = ["open": "/app/notifications/\(self.idB)", "id": self.idB]
        XCTAssertEqual(
            NoticeLiveTap.resolve(
                requestIdentifier: localID, userInfo: forged, book: book,
                pairingScope: self.scopeA, journalGeneration: self.generation
            ),
            self.idA
        )
        XCTAssertNil(NoticeLiveTap.resolve(
            requestIdentifier: "solstone.notice.99999999999999999999999999999999", userInfo: forged,
            book: book, pairingScope: self.scopeA, journalGeneration: self.generation
        ))
        XCTAssertNil(NoticeLiveTap.resolve(
            requestIdentifier: localID, userInfo: forged, book: book,
            pairingScope: self.scopeB, journalGeneration: self.generation
        ))
        XCTAssertNil(NoticeLiveTap.resolve(
            requestIdentifier: localID, userInfo: forged, book: book,
            pairingScope: self.scopeA, journalGeneration: self.otherGeneration
        ))
        XCTAssertNil(NoticeLiveTap.resolve(
            requestIdentifier: localID, userInfo: forged, book: book,
            pairingScope: "", journalGeneration: self.generation
        ))
    }

    func testNoticeLiveOpeningLockHygieneAllowsReentrantOpenerAndStoreLoad() {
        let scopeA = self.scopeA
        let generation = self.generation
        let localID = "solstone.notice.11111111111111111111111111111111"
        var book = NoticeEngine.NoticeBook(pairingScope: scopeA, generation: generation, feedRevision: 1)
        book.entries[self.idA] = NoticeEngine.BookEntry(
            settled: true, outstanding: true, revision: 1, osID: localID, seenRead: false, touchedSeq: 1
        )
        let openingBox = OSAllocatedUnfairLock<NoticeLiveOpening?>(initialState: nil)
        let store = ReentrantNoticeStore(book: book) {
            // Re-entering noteScope while store.load() runs must NOT deadlock.
            openingBox.withLock { $0 }?.noteScope(pairingScope: scopeA, journal: generation)
        }
        let opened = OSAllocatedUnfairLock<[String]>(initialState: [])
        let opening = NoticeLiveOpening(store: store, pairingScope: scopeA, journal: generation) { id in
            opened.withLock { $0.append(id) }
            // Re-entering noteScope inside opener must NOT deadlock.
            openingBox.withLock { $0 }?.noteScope(pairingScope: scopeA, journal: generation)
        }
        openingBox.withLock { $0 = opening }
        XCTAssertTrue(opening.retain(identifier: localID, userInfo: [:]))
        XCTAssertEqual(opened.withLock { $0 }, [self.idA])
    }

    // MARK: - Helpers

    private struct Rig {
        let transport: ScriptedTransport
        let poster: ScriptedPoster
        let store: NoticeLiveMemoryStore
        let clock: ScriptedClock
        let loop: NoticeLiveLoop
    }

    private func makeRig(
        book: NoticeEngine.NoticeBook? = nil,
        backoffMinMs: UInt64 = 10,
        backoffMaxMs: UInt64 = 100,
        backoffJitterPct: UInt8 = 0
    ) -> Rig {
        let initial = book ?? .empty(pairingScope: self.scopeA)
        let transport = ScriptedTransport()
        let poster = ScriptedPoster()
        let store = NoticeLiveMemoryStore(load: .readable(initial))
        let clock = ScriptedClock()
        let loop = NoticeLiveLoop(
            transport: transport,
            poster: poster,
            store: store,
            clock: clock,
            consent: self.consentOn,
            foregroundActive: false,
            backoffMinMs: backoffMinMs,
            backoffMaxMs: backoffMaxMs,
            backoffJitterPct: backoffJitterPct
        )
        return Rig(transport: transport, poster: poster, store: store, clock: clock, loop: loop)
    }

    private func http(_ json: [String: Any], status: Int = 200) -> NoticeLiveHTTP {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        return NoticeLiveHTTP(status: status, body: data)
    }

    private func listJSON(revision: UInt64, unreadTotal: Int? = 0) -> [String: Any] {
        var obj: [String: Any] = [
            "protocol_version": 1,
            "generation": self.generation,
            "revision": revision,
            "items": [],
        ]
        if let unreadTotal { obj["unread_total"] = unreadTotal }
        return obj
    }

    private func readyJSON() -> [String: Any] {
        ["protocol_version": 1]
    }

    private func snapshotJSON(revision: UInt64, items: [[String: Any]] = []) -> [String: Any] {
        [
            "protocol_version": 1,
            "generation": self.generation,
            "revision": revision,
            "items": items,
        ]
    }

    private func changesJSON(revision: UInt64, links: Bool, items: [[String: Any]], reset: Bool = false) -> [String: Any] {
        [
            "protocol_version": 1,
            "generation": self.generation,
            "revision": revision,
            "reset": reset,
            "sealed_notice_links": links,
            "items": items,
        ]
    }

    private func detailJSON(_ id: String, title: String, body: String, state: String = "event", read: Bool = false) -> [String: Any] {
        [
            "protocol_version": 1,
            "generation": self.generation,
            "item": [
                "id": id,
                "state": state,
                "read": read,
                "title": title,
                "body": body,
            ],
        ]
    }

    private func sealOpen(_ open: String, key: Data) throws -> String {
        let payload = Data(#"{"v":1,"kind":"notice","title":"T","body":"B","open":"\#(open)"}"#.utf8)
        var padded = Data(capacity: 1024)
        padded.append(payload)
        padded.append(0x80)
        padded.append(Data(repeating: 0x00, count: 1024 - padded.count))
        let sealed = try AES.GCM.seal(padded, using: SymmetricKey(data: key), authenticating: Data([0x01]))
        let envelope = Data([0x01]) + (try XCTUnwrap(sealed.combined))
        return envelope.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func until(_ predicate: @escaping @Sendable () async -> Bool) async {
        for _ in 0..<200 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private nonisolated final class ReentrantNoticeStore: NoticeLiveStoring, Sendable {
    let book: NoticeEngine.NoticeBook
    let onLoad: @Sendable () -> Void
    init(book: NoticeEngine.NoticeBook, onLoad: @escaping @Sendable () -> Void) {
        self.book = book
        self.onLoad = onLoad
    }
    func load() -> NoticeLiveLoad { self.onLoad(); return .readable(self.book) }
    func save(_ book: NoticeEngine.NoticeBook) -> NoticeLiveSave { .saved }
    func token() -> UInt64 { 1 }
}

private nonisolated final class ScriptedTransport: NoticeLiveTransport, Sendable {
    private struct State: Sendable {
        var calls: [NoticeLiveCall] = []
        var queue: [NoticeLiveHTTP] = []
        var waiters: [UUID: CheckedContinuation<NoticeLiveHTTP, Error>] = [:]
        var cancels = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func enqueue(_ response: NoticeLiveHTTP) {
        let waiter: CheckedContinuation<NoticeLiveHTTP, Error>? = self.state.withLock { state in
            if let first = state.waiters.keys.first, let cont = state.waiters.removeValue(forKey: first) {
                return cont
            }
            state.queue.append(response)
            return nil
        }
        waiter?.resume(returning: response)
    }

    func get(path: String, timeout: Duration, maxBytes: Int) async throws -> NoticeLiveHTTP {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let immediate: NoticeLiveHTTP? = self.state.withLock { state in
                    state.calls.append(NoticeLiveCall(path: path, timeout: timeout, maxBytes: maxBytes))
                    if !state.queue.isEmpty {
                        return state.queue.removeFirst()
                    }
                    state.waiters[id] = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: {
            let cont = self.state.withLock { $0.waiters.removeValue(forKey: id) }
            cont?.resume(throwing: CancellationError())
        }
    }

    func cancelWaiters() {
        let waiters = self.state.withLock { state -> [CheckedContinuation<NoticeLiveHTTP, Error>] in
            state.cancels += 1
            let all = Array(state.waiters.values)
            state.waiters.removeAll()
            return all
        }
        for cont in waiters {
            cont.resume(throwing: CancellationError())
        }
    }

    func callsSnapshot() -> [NoticeLiveCall] { self.state.withLock { $0.calls } }
    func cancelCount() -> Int { self.state.withLock { $0.cancels } }
}

private nonisolated final class ScriptedPoster: NoticeLivePosting, Sendable {
    private struct State: Sendable {
        var posts: [NoticeLivePost] = []
        var removed: Set<String> = []
        var items: [NoticeLiveOSItem] = []
        var snapshotCalls = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func seed(_ item: NoticeLiveOSItem) {
        self.state.withLock { $0.items.append(item) }
    }

    func post(_ post: NoticeLivePost) async -> Bool {
        self.state.withLock {
            $0.posts.append(post)
            $0.items.append(NoticeLiveOSItem(
                identifier: post.identifier, verifiedNoticeID: nil, category: NoticeLivePresenter.noticeCategory, liveActivity: false, isLocalNotice: true
            ))
        }
        return true
    }

    func remove(_ identifiers: Set<String>) async {
        self.state.withLock {
            $0.removed.formUnion(identifiers)
            $0.items.removeAll { identifiers.contains($0.identifier) }
        }
    }

    func snapshot() async -> [NoticeLiveOSItem] {
        self.state.withLock {
            $0.snapshotCalls += 1
            return $0.items
        }
    }

    func postsSnapshot() -> [NoticeLivePost] { self.state.withLock { $0.posts } }
    func removedIDs() -> Set<String> { self.state.withLock { $0.removed } }
    func snapshotCallCount() -> Int { self.state.withLock { $0.snapshotCalls } }
}

private nonisolated final class ScriptedClock: NoticeLiveClock, Sendable {
    private let sleeps = OSAllocatedUnfairLock<[Duration]>(initialState: [])

    func sleep(_ duration: Duration) async {
        self.sleeps.withLock { $0.append(duration) }
        await Task.yield()
    }

    func sleepsSnapshot() -> [Duration] { self.sleeps.withLock { $0 } }
}

private nonisolated final class CancellableWakeClock: NoticeLiveClock, Sendable {
    private let count = OSAllocatedUnfairLock<Int>(initialState: 0)

    func sleep(_ duration: Duration) async {
        self.count.withLock { $0 += 1 }
        try? await Task.sleep(for: duration)
    }

    func sleepingCount() -> Int { self.count.withLock { $0 } }
}

private nonisolated final class NoticeTransportURLProtocol: URLProtocol, @unchecked Sendable {
    enum Response: Sendable {
        case immediate(HTTPURLResponse, Data)
        case redirect(HTTPURLResponse, URLRequest)
        case stallAfterHeaders(HTTPURLResponse)
    }
    typealias Handler = @Sendable (URLRequest) throws -> Response
    private static let handlerBox = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    private let stopped = OSAllocatedUnfairLock<Bool>(initialState: false)
    static var handler: Handler? {
        get { self.handlerBox.withLock { $0 } }
        set { self.handlerBox.withLock { $0 = newValue } }
    }

    nonisolated override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "127.0.0.1"
    }

    nonisolated override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    nonisolated override func startLoading() {
        guard let handler = Self.handler else { return }
        do {
            switch try handler(self.request) {
            case .immediate(let resp, let data):
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            case .redirect(let resp, let redirectRequest):
                self.client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: resp)
                if !self.stopped.withLock({ $0 }) {
                    self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocolDidFinishLoading(self)
                }
            case .stallAfterHeaders(let resp):
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            }
        } catch {
            self.client?.urlProtocol(self, didFailWithError: error)
        }
    }

    nonisolated override func stopLoading() {
        self.stopped.withLock { $0 = true }
    }
}
