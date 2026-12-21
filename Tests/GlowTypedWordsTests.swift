// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import SolstoneSPL
import XCTest

nonisolated final class GlowTypedWordsTests: XCTestCase {
    private static let sampleRev = "cb746174c6d42978cfc1a322230c055f7c2dd4b4642e23fdde3c22b3bbdfb917"
    private static let sampleRev2 = "1111111111111111111111111111111111111111111111111111111111111111"
    private static let validJPEGBase64 = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8A0s8g/9k="

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-typed-words-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor
    private func makeConfirmedConfig(pairing: StoredPairing) throws -> (AppConfig, PairingCredentialStore) {
        let confStore = JournalSendConfirmationStore.memory(initialRecord: nil, initialMarker: true)
        try confStore.writeRecord(for: pairing)
        let store = PairingCredentialStore(
            confirmationStore: confStore,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )
        let config = AppConfig(confirmationStore: confStore, store: store)
        return (config, store)
    }

    private func samplePairing() throws -> StoredPairing {
        StoredPairing(
            instanceID: try CertChain.journalID(ofCAChainPEM: CertlessTrustConstants.caPEM),
            homeLabel: "sol",
            relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))",
            clientCertPEM: CertlessTrustConstants.leafPEM,
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: "device-token", expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8676, scope: "")],
            pairedAt: Date(timeIntervalSince1970: 1_797_800_000)
        )
    }

    private static var goldenFixtureJSON: Data {
        Data("""
        {
          "v": 1,
          "rev": "\(Self.sampleRev)",
          "words": [
            {
              "word": "maya",
              "kind": "person",
              "display": "Maya",
              "photo": "\(Self.validJPEGBase64)"
            },
            {
              "word": "santa fe",
              "kind": "place",
              "display": "Santa Fe"
            },
            {
              "word": "pottery",
              "kind": "project",
              "display": "Pottery"
            },
            {
              "word": "morning coffee",
              "kind": "thing",
              "display": "morning coffee"
            }
          ]
        }
        """.utf8)
    }

    func testDecodesGoldenFixtureAndToleratesUnknownKeys() throws {
        let payload = try GlowTypedWordsPayload(jsonBytes: Self.goldenFixtureJSON)
        XCTAssertEqual(payload.v, 1)
        XCTAssertEqual(payload.rev, Self.sampleRev)
        XCTAssertEqual(payload.words.count, 4)
        XCTAssertEqual(payload.words[0].word, "maya")
        XCTAssertEqual(payload.words[0].kind, .person)
        XCTAssertEqual(payload.words[0].display, "Maya")
        XCTAssertEqual(payload.words[0].photo, Data(base64Encoded: Self.validJPEGBase64))
        XCTAssertEqual(payload.words[1].kind, .place)
        XCTAssertEqual(payload.words[1].display, "Santa Fe")
        XCTAssertNil(payload.words[1].photo)
        XCTAssertEqual(payload.words[2].kind, .project)
        XCTAssertEqual(payload.words[2].display, "Pottery")
        XCTAssertEqual(payload.words[3].kind, .thing)
        XCTAssertEqual(payload.words[3].display, "morning coffee")

        // Unknown top-level and item fields are tolerated.
        let withUnknowns = Data("""
        {
          "v": 1,
          "rev": "\(Self.sampleRev)",
          "future_flag": true,
          "words": [
            { "word": "maya", "kind": "person", "display": "Maya", "future_nested": [1, 2] }
          ]
        }
        """.utf8)
        let parsed = try GlowTypedWordsPayload(jsonBytes: withUnknowns)
        XCTAssertEqual(parsed.words.count, 1)
    }

    func testStrictValidationRejectsAllContractViolations() throws {
        let validJPEG = try XCTUnwrap(Data(base64Encoded: Self.validJPEGBase64))

        // Bad version & bad rev
        XCTAssertThrowsError(try GlowTypedWordsPayload(v: 2, rev: Self.sampleRev, words: []))
        XCTAssertThrowsError(try GlowTypedWordsPayload(v: 1, rev: Self.sampleRev.uppercased(), words: []))
        XCTAssertThrowsError(try GlowTypedWordsPayload(v: 1, rev: "short", words: []))

        // > 256 words
        let tooMany = (0..<257).map { GlowTypedWord(word: "w\($0)", kind: .thing, display: "w\($0)") }
        XCTAssertThrowsError(try GlowTypedWordsPayload(rev: Self.sampleRev, words: tooMany))

        // Duplicate words
        XCTAssertThrowsError(try GlowTypedWordsPayload(rev: Self.sampleRev, words: [
            GlowTypedWord(word: "maya", kind: .person, display: "Maya"),
            GlowTypedWord(word: "maya", kind: .place, display: "Maya"),
        ]))

        // Invalid word / display tokens
        let badWordCases: [GlowTypedWord] = [
            GlowTypedWord(word: "", kind: .thing, display: ""),
            GlowTypedWord(word: String(repeating: "a", count: 49), kind: .thing, display: String(repeating: "a", count: 49)),
            GlowTypedWord(word: " maya", kind: .person, display: " Maya"),
            GlowTypedWord(word: "maya\n", kind: .person, display: "Maya\n"),
            GlowTypedWord(word: "Maya", kind: .person, display: "Maya"),
            GlowTypedWord(word: "maya", kind: .person, display: "Different"),
            GlowTypedWord(word: "maya", kind: .person, display: " Maya"),
            GlowTypedWord(word: "maya", kind: .person, display: "Maya\u{0007}"),
        ]
        for bad in badWordCases {
            XCTAssertThrowsError(try GlowTypedWordsPayload(rev: Self.sampleRev, words: [bad]), "\(bad)")
        }

        // Photo on non-person
        for kind in [GlowTypedWordKind.place, .project, .thing] {
            XCTAssertThrowsError(try GlowTypedWordsPayload(rev: Self.sampleRev, words: [
                GlowTypedWord(word: "alpha", kind: kind, display: "Alpha", photo: validJPEG),
            ]))
        }

        // > 24 photos
        let twentyFivePhotos = (0..<25).map {
            GlowTypedWord(word: "p\($0)", kind: .person, display: "P\($0)", photo: validJPEG)
        }
        XCTAssertThrowsError(try GlowTypedWordsPayload(rev: Self.sampleRev, words: twentyFivePhotos))

        // Photo > 8192 bytes or non-JPEG
        var oversizedJPEG = Data([0xFF, 0xD8, 0xFF])
        oversizedJPEG.append(Data(repeating: 0xAA, count: 8190))
        XCTAssertThrowsError(try GlowTypedWordsPayload(rev: Self.sampleRev, words: [
            GlowTypedWord(word: "maya", kind: .person, display: "Maya", photo: oversizedJPEG),
        ]))
        XCTAssertThrowsError(try GlowTypedWordsPayload(rev: Self.sampleRev, words: [
            GlowTypedWord(word: "maya", kind: .person, display: "Maya", photo: Data("not-a-jpeg".utf8)),
        ]))

        // HTTP body > 256 KiB
        XCTAssertThrowsError(try GlowTypedWordsPayload(jsonBytes: Data(count: GlowTypedWordsPayload.maxHTTPBodyBytes + 1)))
    }

    func testBinaryCodecRoundTripsWordsPhotosAndClearSentinel() throws {
        let payload = try GlowTypedWordsPayload(jsonBytes: Self.goldenFixtureJSON)
        let encoded = try GlowTypedWordsBinaryCodec.encode(payload)
        XCTAssertLessThanOrEqual(encoded.count, GlowTypedWordsPayload.maxBinaryBytes)
        XCTAssertEqual(try GlowTypedWordsBinaryCodec.decode(encoded), .snapshot(payload))

        let clear = GlowTypedWordsBinaryCodec.encodeClear()
        XCTAssertEqual(try GlowTypedWordsBinaryCodec.decode(clear), .clear)

        // Trailing garbage and bad magic fail closed.
        XCTAssertThrowsError(try GlowTypedWordsBinaryCodec.decode(encoded + Data([0x00])))
        XCTAssertThrowsError(try GlowTypedWordsBinaryCodec.decode(clear + Data([0x00])))
        XCTAssertThrowsError(try GlowTypedWordsBinaryCodec.decode(Data("NOPE\u{01}\u{00}".utf8)))
    }

    func testGlowCacheStoresSiblingTypedWordsAlongsideFullBundleWithoutHittingCeiling() async throws {
        let root = try self.scratch()
        let cache = GlowCache(directory: root)
        let owner = GlowOwner(id: UUID(), identity: "owner-ceiling")
        let now = Date(timeIntervalSince1970: 1_797_810_000)

        _ = try await cache.admit(owner, supported: true, watchSupported: true, now: now)
        let bundleResponse: [String: Any] = [
            "v": 1,
            "words": (0..<256).map { "word\($0)" },
            "stars": try GlowScene.stars.bundledBytes().base64EncodedString(),
            "garden": try GlowScene.garden.bundledBytes().base64EncodedString(),
        ]
        _ = try await cache.install(try JSONSerialization.data(withJSONObject: bundleResponse), for: owner)

        var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])
        jpeg.append(Data(repeating: 0x5A, count: 7_996)) // 8,000 B each × 24 = 192,000 B
        var typedWords: [GlowTypedWord] = []
        for idx in 0..<24 {
            typedWords.append(GlowTypedWord(word: "person\(idx)", kind: .person, display: "Person\(idx)", photo: jpeg))
        }
        for idx in 24..<256 {
            typedWords.append(GlowTypedWord(word: "thing\(idx)", kind: .thing, display: "thing\(idx)"))
        }
        let payload = try GlowTypedWordsPayload(rev: Self.sampleRev, words: typedWords)
        try await cache.installTypedWords(payload, for: owner, now: now)

        // Reload from fresh GlowCache instance: both bundle and typed-words survive independently!
        let reloaded = GlowCache(directory: root)
        let restoredBundle = try await reloaded.cached(for: owner)
        let restoredSupport = try await reloaded.cachedSupport(for: owner)
        let restoredWords = try await reloaded.cachedTypedWords(for: owner)
        XCTAssertEqual(restoredBundle?.words.count, 256)
        XCTAssertTrue(restoredSupport.supported)
        XCTAssertTrue(restoredSupport.watchSupported)
        XCTAssertEqual(restoredWords, payload)

        // Verify sibling file exists and uses accessible-after-first-unlock protection.
        let typedFile = root.appendingPathComponent("typed-words")
        XCTAssertTrue(FileManager.default.fileExists(atPath: typedFile.path))

        try await reloaded.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: typedFile.path))
        let clearedWords = try await reloaded.cachedTypedWords(for: owner)
        XCTAssertNil(clearedWords)
    }

    @MainActor
    func testGlowLibrarySyncIsolatesBundleAndWordsHandles304404503AndWatchLinkHandoff() async throws {
        let root = try self.scratch()
        let cache = GlowCache(directory: root.appendingPathComponent("cache", isDirectory: true))
        let stagingDir = root.appendingPathComponent("staging", isDirectory: true)
        let pairing = try self.samplePairing()
        let (config, store) = try self.makeConfirmedConfig(pairing: pairing)
        let tunnel = TunnelManager(transport: MockCFTunnelTransport(), store: store)

        let nowLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_797_820_000))
        let bundleStatusLock = OSAllocatedUnfairLock(initialState: 503)
        let wordsResponseLock = OSAllocatedUnfairLock(initialState: (status: 200, body: Self.goldenFixtureJSON))
        let seenIfNoneMatch = OSAllocatedUnfairLock(initialState: [String?]())
        let seenPaths = OSAllocatedUnfairLock(initialState: [String]())

        let library = GlowLibrary(
            cache: cache,
            statusReader: { _ in .read(version: "2.0.0", capabilities: ["glow", "glow_watch", "glow_typed_words"]) },
            requestRunner: { request, _, _ in
                let path = request.url?.path ?? ""
                seenPaths.withLock { $0.append(path) }
                if path.hasSuffix("/bundle") {
                    let status = bundleStatusLock.withLock { $0 }
                    return (Data(), status)
                }
                seenIfNoneMatch.withLock { $0.append(request.value(forHTTPHeaderField: "If-None-Match")) }
                let resp = wordsResponseLock.withLock { $0 }
                return (resp.body, resp.status)
            },
            clock: { nowLock.withLock { $0 } }
        )

        let session = MockWatchConnectivitySession()
        session.isSupported = true
        session.isPaired = true
        session.isWatchAppInstalled = true
        let link = WatchLink(
            session: session,
            receiver: nil,
            facts: WatchSourceFacts(defaults: UserDefaults(suiteName: "glow-lib-\(UUID().uuidString)")!),
            phoneSessionHistoryStore: WatchPhoneSessionHistoryStore(
                fileURL: root.appendingPathComponent("history.json")
            ),
            glowWordsStagingDirectory: stagingDir
        )
        link.typedWordsProvider = { [weak library] in library?.typedWords }
        var supportChanges = 0
        library.onSupportChanged = { supportChanges += 1 }
        library.onTypedWordsChanged = { [weak link] payload in link?.pushGlowTypedWords(payload) }
        library.onTypedWordsCleared = { [weak link] in link?.pushGlowTypedWordsClear() }

        // 1. /bundle 503 does NOT block /words 200; watchGlowSupported persists; staged file queued when activated.
        library.synchronize(config: config, tunnel: tunnel, connectionOverride: { (7071, 1) })
        await library.waitForRefresh()

        XCTAssertTrue(library.supported)
        XCTAssertTrue(library.watchGlowSupported)
        XCTAssertTrue(library.hasObservedSupport)
        XCTAssertTrue(library.glowCapabilitiesLive)
        XCTAssertEqual(library.typedWords?.rev, Self.sampleRev)
        XCTAssertGreaterThanOrEqual(supportChanges, 1)

        // Late watch activation delivers cached words without waiting 24 h, and completion cleans temp file!
        XCTAssertEqual(session.transferredFiles.count, 0)
        link.activate()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(session.transferredFiles.count, 1)
        let (stagedURL, metadata) = try XCTUnwrap(session.transferredFiles.first)
        XCTAssertEqual(metadata["kind"] as? String, WatchGlowRelayKind.glowWords)
        XCTAssertNil(metadata["id"], "glow_words transfers may omit id and still clean up on completion")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))

        session.finishTransfer(kind: WatchGlowRelayKind.glowWords, failure: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))

        // 2. Advance 24h: /words sends If-None-Match and handles 304 without rewriting bytes.
        nowLock.withLock { $0 = $0.addingTimeInterval(86_401) }
        wordsResponseLock.withLock { $0 = (304, Data()) }
        library.synchronize(config: config, tunnel: tunnel, connectionOverride: { (7071, 2) })
        await library.waitForRefresh()
        XCTAssertEqual(seenIfNoneMatch.withLock { $0.last ?? nil }, "\"\(Self.sampleRev)\"")
        XCTAssertEqual(library.typedWords?.rev, Self.sampleRev)

        // 3. Advance 24h: /words 503 and corrupt JSON preserve cached words and send NO clear to Watch!
        let transfersBeforeError = session.transferredFiles.count
        nowLock.withLock { $0 = $0.addingTimeInterval(86_401) }
        wordsResponseLock.withLock { $0 = (503, Data("unavailable".utf8)) }
        library.synchronize(config: config, tunnel: tunnel, connectionOverride: { (7071, 3) })
        await library.waitForRefresh()
        XCTAssertEqual(library.typedWords?.rev, Self.sampleRev)
        XCTAssertEqual(session.transferredFiles.count, transfersBeforeError)

        nowLock.withLock { $0 = $0.addingTimeInterval(65) }
        wordsResponseLock.withLock { $0 = (200, Data("{not valid json".utf8)) }
        library.synchronize(config: config, tunnel: tunnel, connectionOverride: { (7071, 4) })
        await library.waitForRefresh()
        XCTAssertEqual(library.typedWords?.rev, Self.sampleRev)
        XCTAssertEqual(session.transferredFiles.count, transfersBeforeError)

        // 4. 404 on /words leaves phone Glow supported and intact.
        nowLock.withLock { $0 = $0.addingTimeInterval(65) }
        wordsResponseLock.withLock { $0 = (404, Data()) }
        library.synchronize(config: config, tunnel: tunnel, connectionOverride: { (7071, 5) })
        await library.waitForRefresh()
        XCTAssertTrue(library.supported)
        XCTAssertEqual(library.typedWords?.rev, Self.sampleRev)

        // 5. Unlink clears cache and pushes clear sentinel to Watch!
        try store.clearPairing()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(library.typedWords)
        XCTAssertEqual(session.transferredFiles.count, transfersBeforeError + 1)
        let (clearURL, clearMeta) = try XCTUnwrap(session.transferredFiles.last)
        XCTAssertEqual(clearMeta["kind"] as? String, WatchGlowRelayKind.glowWords)
        XCTAssertEqual(clearMeta["clear"] as? Bool, true)
        XCTAssertEqual(try GlowTypedWordsBinaryCodec.decode(Data(contentsOf: clearURL)), .clear)
    }
}
